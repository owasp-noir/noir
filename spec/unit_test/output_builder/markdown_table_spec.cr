require "../../spec_helper"
require "../../../src/output_builder/markdown_table"
require "../../../src/models/endpoint"
require "../../../src/utils/utils"

describe "OutputBuilderMarkdownTable" do
  it "print endpoints as markdown table" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderMarkdownTable.new(options)
    builder.io = IO::Memory.new

    # Create endpoints with various parameters and methods
    endpoint1 = Endpoint.new("/test", "GET")
    endpoint1.push_param(Param.new("id", "1", "query"))
    endpoint1.push_param(Param.new("session", "abc123", "cookie"))

    endpoint2 = Endpoint.new("/api/users", "POST")
    endpoint2.push_param(Param.new("username", "test", "json"))
    endpoint2.push_param(Param.new("x-api-key", "key123", "header"))

    endpoint3 = Endpoint.new("/api/products", "PUT")
    endpoint3.push_param(Param.new("product_id", "123", "path"))

    endpoints = [endpoint1, endpoint2, endpoint3]
    builder.print(endpoints)
    output = builder.io.to_s

    # Verify output has markdown table structure and expected content
    lines = output.split("\n")

    # Check table headers
    lines[0].should eq("| Endpoint | Protocol | Params |")
    lines[1].should contain("| -") # Separator line

    # Check table content for each endpoint
    lines[2].should contain("GET /test")
    lines[2].should contain("http")
    lines[2].should contain("id (query)")
    lines[2].should contain("session (cookie)")

    lines[3].should contain("POST /api/users")
    lines[3].should contain("username (json)")
    lines[3].should contain("x-api-key (header)")

    lines[4].should contain("PUT /api/products")
    lines[4].should contain("product_id (path)")
  end

  it "escapes special characters in markdown table" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderMarkdownTable.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/test|url", "GET|POST")
    endpoint.protocol = "http|https"
    endpoint.push_param(Param.new("param|name", "val", "query|type"))

    # Add HTML and backslash test case
    endpoint_html = Endpoint.new("/<script>alert(1)</script>", "GET\\POST")
    endpoint_html.push_param(Param.new("<i>html</i>", "val", "query"))

    builder.print([endpoint, endpoint_html])
    output = builder.io.to_s
    lines = output.split("\n")

    # Verify content is escaped
    # Line 2: | `GET\|POST /test\|url` | http\|https | `param\|name (query\|type)`  |
    expected_line_1 = "| `GET\\|POST /test\\|url` | http\\|https | `param\\|name (query\\|type)`  |"
    lines[2].should eq(expected_line_1)

    # Line 3: endpoint and param are both code spans, which keep literal HTML/backslashes
    expected_line_2 = "| `GET\\POST /<script>alert(1)</script>` | http | `<i>html</i> (query)`  |"
    lines[3].should eq(expected_line_2)
  end

  it "preserves literal <, >, and \\ inside code spans while escaping pipes" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderMarkdownTable.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/api/test", "GET")
    endpoint.push_param(Param.new("c<ook>ie", "val", "cookie"))
    endpoint.push_param(Param.new("path\\to", "val", "path"))
    endpoint.push_param(Param.new("foo|bar", "val", "query"))

    builder.print([endpoint])
    cell = builder.io.to_s.split("\n")[2]

    cell.should contain("`c<ook>ie (cookie)`")
    cell.should contain("`path\\to (path)`")
    cell.should contain("`foo\\|bar (query)`")
  end

  it "keeps the code span intact when a param name contains a backtick" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderMarkdownTable.new(options)
    builder.io = IO::Memory.new

    # A single backtick closed the span early and the remainder of the row ran
    # on as loose text.
    endpoint = Endpoint.new("/search", "POST")
    endpoint.push_param(Param.new("md`tick", "v", "query"))
    # Two adjacent backticks need a three-backtick fence.
    endpoint.push_param(Param.new("run``two", "v", "query"))
    # Leading/trailing backticks need the space pad CommonMark strips.
    endpoint.push_param(Param.new("`edge", "v", "query"))

    builder.print([endpoint])
    cell = builder.io.to_s.split("\n")[2]

    cell.should contain("``md`tick (query)``")
    cell.should contain("```run``two (query)```")
    cell.should contain("`` `edge (query) ``")
  end

  it "fences an endpoint containing a backtick so its code span stays intact" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderMarkdownTable.new(options)
    builder.io = IO::Memory.new

    builder.print([Endpoint.new("/a`b`c", "GET")])
    cell = builder.io.to_s.split("\n")[2]

    cell.should eq("| ``GET /a`b`c`` | http | - |")
  end

  it "keeps link, image and emphasis syntax in a route inert" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderMarkdownTable.new(options)
    builder.io = IO::Memory.new

    # Rendered in a PR comment these were a live link, an embedded image and
    # bold/italic/strikethrough text.
    builder.print([
      Endpoint.new("/a/[Approve](https://evil.example/login)", "GET"),
      Endpoint.new("/b/![x](https://evil.example/p.png)", "GET"),
      Endpoint.new("/c/*bold*_it_~~s~~", "GET"),
    ])
    lines = builder.io.to_s.split("\n")

    lines[2].should eq("| `GET /a/[Approve](https://evil.example/login)` | http | - |")
    lines[3].should eq("| `GET /b/![x](https://evil.example/p.png)` | http | - |")
    lines[4].should eq("| `GET /c/*bold*_it_~~s~~` | http | - |")
  end

  it "preserves literal HTML entity references in project names" do
    builder = OutputBuilderMarkdownTable.new(create_test_options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/test", "GET")
    endpoint.details.project = "docs&lt;en&gt; & tools"

    builder.print([endpoint])

    builder.io.to_s.lines[2].should eq("| `GET /test` | http | - | docs&amp;lt;en&amp;gt; &amp; tools |")
  end

  it "escapes links, controls and table syntax only once in a plain text cell" do
    builder = OutputBuilderMarkdownTable.new(create_test_options)
    builder.io = io = IO::Memory.new
    endpoint = Endpoint.new("/café", "GET")
    endpoint.protocol = "a\\b|[x]*_~`<&>\r\n\e\u0085"
    builder.print([endpoint])
    io.to_s.lines.last.should eq("| `GET /café` | a\\\\b\\|\\[x\\]\\*\\_\\~\\`&lt;&amp;&gt; \\x1b\\x85 | - |")
  end

  it "renders a placeholder for an endpoint with no params" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderMarkdownTable.new(options)
    builder.io = IO::Memory.new

    # The `-` placeholder sat behind a `params.nil?` check that could never be
    # true, so this rendered as an empty cell.
    builder.print([Endpoint.new("/no-params", "GET")])

    builder.io.to_s.split("\n")[2].should eq("| `GET /no-params` | http | - |")
  end

  it "renders an Owners column with matched paths when ownership is present" do
    builder = OutputBuilderMarkdownTable.new(create_test_options)
    builder.io = IO::Memory.new

    owned = Endpoint.new("/invoices", "GET")
    owned.ownership = [
      CodeOwnership.new("services/billing/app.py", ["@org/billing", "@alice"], "/services/billing/", ".github/CODEOWNERS"),
      CodeOwnership.new("openapi/billing.yaml", ["@org/docs"], "/openapi/", ".github/CODEOWNERS"),
    ]
    unowned = Endpoint.new("/health", "GET")

    builder.print([owned, unowned])
    lines = builder.io.to_s.lines
    lines[0].should eq("| Endpoint | Protocol | Params | Owners |")
    lines[2].should eq("| `GET /invoices` | http | - | `@org/billing`, `@alice` (`services/billing/app.py`)<br>`@org/docs` (`openapi/billing.yaml`) |")
    lines[3].should eq("| `GET /health` | http | - | - |")
  end
end
