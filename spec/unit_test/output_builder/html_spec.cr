require "../../spec_helper"
require "file_utils"
require "../../../src/output_builder/html"
require "../../../src/models/endpoint"
require "../../../src/models/passive_scan"
require "../../../src/utils/utils"

describe "OutputBuilderHtml" do
  it "print with only endpoints" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/test", "GET")
    endpoint.push_param(Param.new("id", "1", "query"))
    endpoints = [endpoint]

    builder.print(endpoints)
    output = builder.io.to_s

    # Verify output is valid HTML and contains expected data
    output.should contain("<!DOCTYPE html>")
    output.should contain("OWASP Noir")
    output.should contain(%(<h1 class="brand-text">))
    output.should contain(%(<th scope="col">Parameter</th>))
    output.should contain(%(<th scope="col">Type</th>))
    output.should contain(%(<th scope="col">Value</th>))
    output.should contain("/test")
    output.should contain("GET")
    output.should contain("id")
    output.should contain("query")
  end

  it "print with endpoints and passive results" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/api/users", "POST")
    endpoint.push_param(Param.new("username", "test", "json"))

    # Create passive scan result using the actual model structure
    scan_yaml = YAML.parse <<-YAML
      id: test-rule
      info:
        name: "Test Rule Name"
        author: ["test-author"]
        severity: "high"
        description: "Test Description"
        reference: ["https://example.com"]
      matchers-condition: "or"
      matchers:
        - type: "regex"
          patterns: ["test"]
          condition: "or"
      category: "secret"
      techs: ["*"]
      YAML
    passive_scan = PassiveScan.new(scan_yaml)
    passive_result = PassiveScanResult.new(
      passive_scan,
      "test.cr",
      10,
      "test finding"
    )

    endpoints = [endpoint]
    passive_results = [passive_result]

    builder.print(endpoints, passive_results)
    output = builder.io.to_s

    # Verify output is valid HTML and contains both endpoints and passive results
    output.should contain("<!DOCTYPE html>")
    output.should contain("/api/users")
    output.should contain("POST")
    output.should contain("username")
    output.should contain("json")
    output.should contain("Test Rule Name")
    output.should contain("test.cr")
    output.should contain("high")
    output.should contain("<code>[REDACTED]</code>")
    output.should_not contain("test finding")
  end

  it "generates summary statistics" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    endpoint1 = Endpoint.new("/users", "GET")
    endpoint2 = Endpoint.new("/users", "POST")
    endpoint2.push_param(Param.new("name", "test", "json"))
    endpoints = [endpoint1, endpoint2]

    builder.print(endpoints)
    output = builder.io.to_s

    output.should contain(%(<dl class="summary" aria-label="Report summary">))
    output.should match(%r{<dt>Endpoints</dt>\s*<dd>2</dd>})
    output.should match(%r{<dt>HTTP Methods</dt>\s*<dd>2</dd>})
    output.should match(%r{<dt>Parameters</dt>\s*<dd>1</dd>})
    output.should match(%r{<dt>Passive Findings</dt>\s*<dd>0</dd>})
  end

  it "counts methods case-insensitively like the method filters" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    builder.print([
      Endpoint.new("/upper", "GET"),
      Endpoint.new("/lower", "get"),
      Endpoint.new("/create", "POST"),
    ])
    output = builder.io.to_s

    output.should match(%r{<dt>HTTP Methods</dt>\s*<dd>2</dd>})
    output.should contain("data-filter-method=\"GET\"")
    output.should contain("data-filter-method=\"POST\"")
  end

  it "escapes HTML special characters" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    # Create endpoint with characters that need escaping
    endpoint = Endpoint.new("/test?a=<script>", "GET")
    endpoint.push_param(Param.new("param<>", "value&\"test\"", "query"))
    endpoints = [endpoint]

    builder.print(endpoints)
    output = builder.io.to_s

    # Verify special characters are escaped
    output.should contain("&lt;script&gt;")
    output.should contain("param&lt;&gt;")
    output.should contain("&amp;")
  end

  it "handles empty endpoints" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    endpoints = [] of Endpoint

    builder.print(endpoints)
    output = builder.io.to_s

    # Verify empty state message
    output.should contain("No endpoints discovered")
    output.should contain("<!DOCTYPE html>")
  end

  it "displays code paths when available" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    details = Details.new(PathInfo.new("src/controllers/users.cr", 42))
    endpoint = Endpoint.new("/users", "GET", [] of Param, details)
    endpoints = [endpoint]

    builder.print(endpoints)
    output = builder.io.to_s

    # Verify code path is shown
    output.should contain("src/controllers/users.cr")
    output.should contain("line 42")
  end

  it "handles all HTTP methods with proper styling" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    endpoints = [
      Endpoint.new("/test", "GET"),
      Endpoint.new("/test", "POST"),
      Endpoint.new("/test", "PUT"),
      Endpoint.new("/test", "PATCH"),
      Endpoint.new("/test", "DELETE"),
      Endpoint.new("/test", "QUERY"),
      Endpoint.new("/test", "OPTIONS"),
    ]

    builder.print(endpoints)
    output = builder.io.to_s

    # Verify method badges
    output.should contain("method-get")
    output.should contain("method-post")
    output.should contain("method-put")
    output.should contain("method-patch")
    output.should contain("method-delete")
    output.should contain("method-query")
    output.should contain("method-default")
  end

  it "assigns a dedicated chip class to QUERY endpoints" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    builder.print([Endpoint.new("/test", "QUERY")])
    output = builder.io.to_s

    output.should contain("method-query")
    output.should_not contain("class=\"method-badge method-default\"")
    output.should contain("chip-query")
  end

  it "handles all parameter types" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/test", "POST")
    endpoint.push_param(Param.new("q", "search", "query"))
    endpoint.push_param(Param.new("data", "{}", "json"))
    endpoint.push_param(Param.new("field", "value", "form"))
    endpoint.push_param(Param.new("Auth", "Bearer", "header"))
    endpoint.push_param(Param.new("session", "abc", "cookie"))
    endpoint.push_param(Param.new("id", "123", "path"))
    endpoints = [endpoint]

    builder.print(endpoints)
    output = builder.io.to_s

    # Verify param type badges
    output.should contain("param-query")
    output.should contain("param-json")
    output.should contain("param-form")
    output.should contain("param-header")
    output.should contain("param-cookie")
    output.should contain("param-path")
  end

  it "displays tags on endpoints" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/api/admin", "GET")
    endpoint.add_tag(Tag.new("admin", "Admin endpoint", "tagger"))
    endpoint.add_tag(Tag.new("auth-required", "Requires authentication", "tagger"))
    endpoints = [endpoint]

    builder.print(endpoints)
    output = builder.io.to_s

    # Verify tags are displayed
    output.should contain("admin")
    output.should contain("auth-required")
    output.should contain("tag-badge")
  end

  it "handles websocket protocol" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/ws/chat", "GET")
    endpoint.protocol = "ws"
    endpoints = [endpoint]

    builder.print(endpoints)
    output = builder.io.to_s

    # Verify websocket protocol badge
    output.should contain("protocol-badge")
    output.should contain("ws")
  end

  it "falls back to default HTML when template reading fails" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    # Create a directory where we expect the template file to be
    # but make it unreadable by pointing to a directory instead
    temp_dir = File.join(Dir.tempdir, "noir_test_#{Process.pid}_#{Time.utc.to_unix_ms}")
    ENV["NOIR_HOME"] = temp_dir
    Dir.mkdir_p(temp_dir)

    # Create a file that will fail to read (e.g., a directory)
    template_path = File.join(temp_dir, "report-template.html")
    Dir.mkdir(template_path)

    begin
      endpoint = Endpoint.new("/test", "GET")
      endpoint.push_param(Param.new("id", "1", "query"))
      endpoints = [endpoint]

      builder.print(endpoints)
      output = builder.io.to_s

      # Should still produce valid HTML output (fallback to default)
      output.should contain("<!DOCTYPE html>")
      output.should contain("OWASP Noir")
      output.should contain("/test")
      output.should contain("GET")
    ensure
      # Clean up
      FileUtils.rm_rf(temp_dir)
      ENV.delete("NOIR_HOME")
    end
  end

  it "renders the theme toggle and a persistence script" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    builder.print([Endpoint.new("/test", "GET")])
    output = builder.io.to_s

    # Toggle control, persistence key, and pre-paint theme init.
    output.should contain("data-action=\"toggle-theme\"")
    output.should contain("aria-pressed")
    output.should contain("noir-theme")
    output.should contain("prefers-color-scheme")
    output.should contain("[data-theme=\"dark\"]")
  end

  it "renders collapsible endpoint cards with a body" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/users", "GET")
    endpoint.push_param(Param.new("id", "1", "query"))
    builder.print([endpoint])
    output = builder.io.to_s

    output.should contain("data-action=\"toggle-card\"")
    output.should contain("aria-expanded")
    output.should contain("aria-controls=\"ep-body-0\"")
    output.should contain("id=\"ep-body-0\"")
    output.should contain("card-collapse")
    output.should contain("card-pane")
    output.should contain("chevron")
  end

  it "renders search and HTTP-method filter chips" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    endpoints = [
      Endpoint.new("/users", "GET"),
      Endpoint.new("/users", "POST"),
    ]
    builder.print(endpoints)
    output = builder.io.to_s

    # Controls and per-card filter metadata.
    output.should contain("id=\"endpoint-search\"")
    output.should contain("data-filter-method=\"GET\"")
    output.should contain("data-filter-method=\"POST\"")
    output.should contain("data-endpoint")
    output.should contain("data-method=\"GET\"")
    output.should contain("data-text=")
    output.should contain("section-count")
    output.should contain("endpoint-no-results")
  end

  it "omits method chips when only one method is present" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    builder.print([Endpoint.new("/a", "GET"), Endpoint.new("/b", "GET")])
    output = builder.io.to_s

    # Search stays, but a single-verb report needs no method chips.
    # (The filter script always references the selector, so assert on the
    # rendered chip attribute form instead.)
    output.should contain("id=\"endpoint-search\"")
    output.should_not contain("data-filter-method=\"")
  end

  it "renders severity filter chips and metadata for passive findings" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    high = YAML.parse <<-YAML
      id: high-rule
      info:
        name: "High Rule"
        author: ["a"]
        severity: "high"
        description: "d"
        reference: ["https://example.com"]
      matchers-condition: "or"
      matchers:
        - type: "regex"
          patterns: ["x"]
          condition: "or"
      category: "secret"
      techs: ["*"]
      YAML
    medium = YAML.parse <<-YAML
      id: medium-rule
      info:
        name: "Medium Rule"
        author: ["a"]
        severity: "medium"
        description: "d"
        reference: ["https://example.com"]
      matchers-condition: "or"
      matchers:
        - type: "regex"
          patterns: ["x"]
          condition: "or"
      category: "misconfig"
      techs: ["*"]
      YAML

    results = [
      PassiveScanResult.new(PassiveScan.new(high), "a.cr", 1, "x"),
      PassiveScanResult.new(PassiveScan.new(medium), "b.cr", 2, "y"),
    ]

    builder.print([Endpoint.new("/test", "GET")], results)
    output = builder.io.to_s

    output.should contain("data-passive")
    output.should contain("data-severity=\"high\"")
    output.should contain("data-severity=\"medium\"")
    output.should contain("data-filter-severity=\"high\"")
    output.should contain("data-filter-severity=\"medium\"")
  end

  it "renders the card/table view toggle with persistence hooks" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    builder.print([Endpoint.new("/test", "GET")])
    output = builder.io.to_s

    output.should contain("data-action=\"set-view\"")
    output.should contain("data-view-mode=\"cards\"")
    output.should contain("data-view-mode=\"table\"")
    output.should contain("table-head")
    output.should contain("noir-view")
  end

  it "keeps compact table mode off the printed page and expands card details" do
    # A portrait A4 page can also match the desktop min-width breakpoint.
    css = HtmlReportAssets::STYLES
    css.should match(/@media screen and \(min-width: [^)]+\)\s*\{\s*html\[data-view="table"\]/)
    print_styles = css.partition("@media print").last
    print_styles.should contain(".card-collapse { display: block; }")
    print_styles.should contain(".group.collapsed .group-body")
    print_styles.should contain(".card-pane { overflow: visible; }")
  end

  it "renders copy buttons with a precomputed curl command" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/api/users", "POST")
    endpoint.push_param(Param.new("username", "test", "json"))

    builder.print([endpoint])
    output = builder.io.to_s

    output.should contain("data-action=\"copy-url\"")
    output.should contain("data-action=\"copy-curl\"")
    output.should contain("data-url=\"/api/users\"")
    output.should contain("curl -i -g -X &#39;POST&#39; &#39;/api/users&#39;")
    output.should contain("Content-Type: application/json")
  end

  it "keeps multipart text fields out of curl's file syntax in copy-as-curl" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/upload.php", "POST")
    endpoint.push_param(Param.new("name", "@/etc/passwd", "form"))
    endpoint.push_param(Param.new("avatar", "", "file"))
    endpoint.push_param(Param.new(".env", "", "file"))

    builder.print([endpoint])
    output = builder.io.to_s

    output.should contain("--form-string &#39;name=@/etc/passwd&#39;")
    output.should contain("-F &#39;avatar=@/path/to/file&#39;")
    output.should contain("-F &#39;.env=@/path/to/file&#39;")
    output.should_not contain("-F &#39;.env=@.env&#39;")
    output.should_not contain("-F &#39;name=")
  end

  it "expands synthetic ANY methods inside the curl attribute" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    builder.print([Endpoint.new("/wildcard", "ANY")])
    output = builder.io.to_s

    output.should contain("curl -i -g -X &#39;GET&#39; &#39;/wildcard&#39;")
    output.should contain("curl -i -g -X &#39;DELETE&#39; &#39;/wildcard&#39;")
    output.should_not contain("curl -i -g -X &#39;ANY&#39;")
  end

  it "omits copy-as-curl for non-HTTP endpoints" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("myapp://profile", "GET")
    endpoint.protocol = "mobile-scheme"

    builder.print([endpoint])
    output = builder.io.to_s

    # The copy-curl selector always appears in the shared script, so assert
    # on markup-only forms: the button title and the data attribute.
    output.should contain("title=\"Copy URL\"")
    output.should_not contain("title=\"Copy as curl\"")
    output.should_not contain("data-curl=")
  end

  it "groups endpoints by first path segment with counts" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    builder.print([
      Endpoint.new("/users/1", "GET"),
      Endpoint.new("/users/2", "POST"),
      Endpoint.new("/admin", "GET"),
    ])
    output = builder.io.to_s

    output.should contain("data-group-key=\"/users\"")
    output.should contain("data-group-key=\"/admin\"")
    output.should contain("class=\"group-header\"")
    output.should contain("data-group-count")
    output.should contain("data-action=\"toggle-group-collapse\"")
    output.should contain("class=\"chip group-toggle\"")
    output.should contain("noir-group")
  end

  it "skips grouping when all endpoints share one group" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    builder.print([Endpoint.new("/users/a", "GET"), Endpoint.new("/users/b", "POST")])
    output = builder.io.to_s

    # CSS/JS always reference group selectors; assert on markup-only forms.
    output.should_not contain("class=\"group-header\"")
    output.should_not contain("class=\"chip group-toggle\"")
  end

  it "skips grouping when every endpoint is its own group" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    builder.print([
      Endpoint.new("/a", "GET"),
      Endpoint.new("/b", "GET"),
      Endpoint.new("/c", "GET"),
    ])
    output = builder.io.to_s

    output.should_not contain("class=\"group-header\"")
    output.should_not contain("class=\"chip group-toggle\"")
  end

  it "groups absolute URLs by authority and first path segment" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    builder.print([
      Endpoint.new("https://api.example.com/v1/users", "GET"),
      Endpoint.new("https://api.example.com/v1/orders", "GET"),
      Endpoint.new("/local/x", "GET"),
    ])
    output = builder.io.to_s

    output.should contain("data-group-key=\"https://api.example.com/v1\"")
    output.should contain("data-group-key=\"/local\"")
  end

  it "renders semantic method and severity styles" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    high = YAML.parse <<-YAML
      id: high-rule
      info:
        name: "High Rule"
        author: ["a"]
        severity: "high"
        description: "d"
        reference: ["https://example.com"]
      matchers-condition: "or"
      matchers:
        - type: "regex"
          patterns: ["x"]
          condition: "or"
      category: "secret"
      techs: ["*"]
      YAML
    info = YAML.parse <<-YAML
      id: info-rule
      info:
        name: "Info Rule"
        author: ["a"]
        severity: "info"
        description: "d"
        reference: ["https://example.com"]
      matchers-condition: "or"
      matchers:
        - type: "regex"
          patterns: ["x"]
          condition: "or"
      category: "misconfig"
      techs: ["*"]
      YAML

    results = [
      PassiveScanResult.new(PassiveScan.new(high), "a.cr", 1, "x"),
      PassiveScanResult.new(PassiveScan.new(info), "b.cr", 2, "y"),
    ]

    builder.print([Endpoint.new("/test", "GET")], results)
    output = builder.io.to_s

    output.should contain("--m-get")
    output.should contain("--m-delete")
    output.should contain("--sev-medium")
    output.should contain("severity-high")
    output.should contain("severity-info")
  end

  # Only the *failure* path of the custom-template feature was covered (an
  # unreadable template falling back to the built-in report). A bare `rescue`
  # in `apply_template` swallows every exception, so a regression in the
  # substitution itself would have silently degraded to the default report with
  # nothing to notice it — the documented `report-template.html` feature had no
  # test that it works at all.
  it "substitutes every placeholder in a custom report template" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    temp_dir = File.join(Dir.tempdir, "noir_tpl_#{Process.pid}_#{Time.utc.to_unix_ms}")
    Dir.mkdir_p(temp_dir)
    ENV["NOIR_HOME"] = temp_dir

    begin
      File.write(File.join(temp_dir, "report-template.html"), <<-TPL)
        <!DOCTYPE html><html><head><%= noir_head %></head><body>
        MARK-HEADER<%= noir_header %>
        MARK-SUMMARY<%= noir_summary %>
        MARK-ENDPOINTS<%= noir_endpoints %>
        MARK-PASSIVE<%= noir_passive_scans %>
        MARK-FOOTER<%= noir_footer %>
        <%= noir_scripts %></body></html>
        TPL

      endpoint = Endpoint.new("/api/users", "GET")
      endpoint.push_param(Param.new("page", "1", "query"))
      scan_yaml = YAML.parse <<-YAML
        id: tpl-rule
        info:
          name: "Test finding"
          author: ["a"]
          severity: "high"
          description: "A finding rendered through the custom template"
          reference: ["https://example.com"]
        matchers-condition: "or"
        matchers:
          - type: "regex"
            patterns: ["x"]
            condition: "or"
        category: "secret"
        techs: ["*"]
        YAML
      finding = PassiveScanResult.new(PassiveScan.new(scan_yaml), "app/config.rb", 4, "SECRET=abc")

      builder.print([endpoint], [finding])
      output = builder.io.to_s

      # The template's own markup survives — this is the custom layout, not the
      # built-in one silently substituted for it.
      output.should contain("MARK-HEADER")
      output.should contain("MARK-SUMMARY")
      output.should contain("MARK-ENDPOINTS")
      output.should contain("MARK-PASSIVE")
      output.should contain("MARK-FOOTER")

      # Every placeholder is consumed; a leftover tag would ship to the browser.
      output.should_not match(/<%=\s*noir_\w+\s*%>/)

      # And each section actually rendered its content.
      output.should contain("data-endpoint")
      output.should contain("/api/users")
      output.should contain("page")
      output.should contain("Test finding")
      output.should contain("noir-theme")
    ensure
      FileUtils.rm_rf(temp_dir)
      ENV.delete("NOIR_HOME")
    end
  end

  it "renders probed status code badges when status_codes flag is enabled" do
    options = {
      "debug"         => YAML::Any.new(false),
      "verbose"       => YAML::Any.new(false),
      "color"         => YAML::Any.new(false),
      "nolog"         => YAML::Any.new(false),
      "output"        => YAML::Any.new(""),
      "status_codes"  => YAML::Any.new(true),
      "exclude_codes" => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    ep_200 = Endpoint.new("/ok", "GET")
    ep_200.details.status_code = 200

    ep_404 = Endpoint.new("/missing", "GET")
    ep_404.details.status_code = 404

    ep_500 = Endpoint.new("/crash", "POST")
    ep_500.details.status_code = 500

    ep_err = Endpoint.new("/down", "GET")
    # nil status_code represents probe error

    builder.print([ep_200, ep_404, ep_500, ep_err])
    output = builder.io.to_s

    output.should contain("<span class=\"status-badge status-2xx\">200</span>")
    output.should contain("<span class=\"status-badge status-4xx\">404</span>")
    output.should contain("<span class=\"status-badge status-5xx\">500</span>")
    output.should contain("<span class=\"status-badge status-error\">error</span>")
  end

  it "does not render status code badges when status probing is disabled" do
    options = {
      "debug"         => YAML::Any.new(false),
      "verbose"       => YAML::Any.new(false),
      "color"         => YAML::Any.new(false),
      "nolog"         => YAML::Any.new(false),
      "output"        => YAML::Any.new(""),
      "status_codes"  => YAML::Any.new(false),
      "exclude_codes" => YAML::Any.new(""),
    }
    builder = OutputBuilderHtml.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/test", "GET")
    endpoint.details.status_code = 200

    builder.print([endpoint])
    output = builder.io.to_s

    output.should_not contain("<span class=\"status-badge")
  end
end
