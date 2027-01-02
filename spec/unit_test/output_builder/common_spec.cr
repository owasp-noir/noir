require "../../spec_helper"
require "../../../src/output_builder/common"
require "../../../src/models/endpoint"
require "../../../src/utils/utils"

describe "OutputBuilderCommon" do
  it "should not display tech by default" do
    options = {
      "debug"          => YAML::Any.new(false),
      "verbose"        => YAML::Any.new(false),
      "color"          => YAML::Any.new(false),
      "nolog"          => YAML::Any.new(false),
      "output"         => YAML::Any.new(""),
      "include_techs"  => YAML::Any.new(false),
      "include_path"   => YAML::Any.new(false),
      "include_callee" => YAML::Any.new(false),
      "ai_context"     => YAML::Any.new(false),
      "status_codes"   => YAML::Any.new(false),
      "exclude_codes"  => YAML::Any.new(""),
    }
    builder = OutputBuilderCommon.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/test", "GET")
    endpoint.details.technology = "scala_akka"
    endpoints = [endpoint]

    builder.print(endpoints)
    output = builder.io.to_s

    # Tech should not be displayed when include_techs is false
    output.should_not contain("tech:")
    output.should_not contain("scala_akka")
  end

  it "should display tech when include_techs flag is set" do
    options = {
      "debug"          => YAML::Any.new(false),
      "verbose"        => YAML::Any.new(false),
      "color"          => YAML::Any.new(false),
      "nolog"          => YAML::Any.new(false),
      "output"         => YAML::Any.new(""),
      "include_techs"  => YAML::Any.new(true),
      "include_path"   => YAML::Any.new(false),
      "include_callee" => YAML::Any.new(false),
      "ai_context"     => YAML::Any.new(false),
      "status_codes"   => YAML::Any.new(false),
      "exclude_codes"  => YAML::Any.new(""),
    }
    builder = OutputBuilderCommon.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/test", "GET")
    endpoint.details.technology = "scala_akka"
    endpoints = [endpoint]

    builder.print(endpoints)
    output = builder.io.to_s

    # Tech should be displayed when include_techs is true
    output.should contain("tech:")
    output.should contain("scala_akka")
  end

  it "should not display tech line when technology is nil" do
    options = {
      "debug"          => YAML::Any.new(false),
      "verbose"        => YAML::Any.new(false),
      "color"          => YAML::Any.new(false),
      "nolog"          => YAML::Any.new(false),
      "output"         => YAML::Any.new(""),
      "include_techs"  => YAML::Any.new(true),
      "include_path"   => YAML::Any.new(false),
      "include_callee" => YAML::Any.new(false),
      "ai_context"     => YAML::Any.new(false),
      "status_codes"   => YAML::Any.new(false),
      "exclude_codes"  => YAML::Any.new(""),
    }
    builder = OutputBuilderCommon.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/test", "GET")
    # Don't set technology (it should be nil)
    endpoints = [endpoint]

    builder.print(endpoints)
    output = builder.io.to_s

    # Tech should not be displayed when technology is nil, even if flag is set
    output.should_not contain("tech:")
  end

  it "should work correctly with both include_path and include_techs" do
    options = {
      "debug"          => YAML::Any.new(false),
      "verbose"        => YAML::Any.new(false),
      "color"          => YAML::Any.new(false),
      "nolog"          => YAML::Any.new(false),
      "output"         => YAML::Any.new(""),
      "include_path"   => YAML::Any.new(true),
      "include_callee" => YAML::Any.new(false),
      "include_techs"  => YAML::Any.new(true),
      "ai_context"     => YAML::Any.new(false),
      "status_codes"   => YAML::Any.new(false),
      "exclude_codes"  => YAML::Any.new(""),
    }
    builder = OutputBuilderCommon.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/test", "GET")
    endpoint.details.technology = "python_flask"
    endpoint.details.add_path(PathInfo.new("/app/test.py", 42))
    endpoints = [endpoint]

    builder.print(endpoints)
    output = builder.io.to_s

    # Both tech and file path should be displayed
    output.should contain("tech:")
    output.should contain("python_flask")
    output.should contain("file:")
    output.should contain("/app/test.py")
    output.should contain("line 42")
  end

  it "should display ai_context when ai_context flag is set" do
    options = {
      "debug"          => YAML::Any.new(false),
      "verbose"        => YAML::Any.new(false),
      "color"          => YAML::Any.new(false),
      "nolog"          => YAML::Any.new(false),
      "output"         => YAML::Any.new(""),
      "include_path"   => YAML::Any.new(false),
      "include_callee" => YAML::Any.new(false),
      "include_techs"  => YAML::Any.new(false),
      "ai_context"     => YAML::Any.new(true),
      "status_codes"   => YAML::Any.new(false),
      "exclude_codes"  => YAML::Any.new(""),
    }
    builder = OutputBuilderCommon.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/test", "GET")
    context = AIContext.new
    context.push_guard(AIContextEntry.new("auth", "auth", source: "express_auth", description: "Protected by auth middleware", confidence: 86))
    context.push_sink(AIContextEntry.new("sql", "User.find_by_sql", source: "callee", line: 12, confidence: 92))
    context.push_signal(AIContextEntry.new("priority_review", "high", source: "heuristic", confidence: 90))
    endpoint.ai_context = context

    builder.print([endpoint])
    output = builder.io.to_s

    output.should contain("ai_context:")
    output.should contain("guards:")
    output.should contain("sql: User.find_by_sql")
    # Confidence must survive plain-text packaging (#2787).
    output.should contain("(conf 86)")
    output.should contain("(conf 92)")
    output.should contain("priority_review: high [heuristic] (conf 90)")
  end

  it "keeps the field and value order across mixed parameter types without mutating them" do
    options = create_test_options
    options["color"] = YAML::Any.new(false)
    builder = OutputBuilderCommon.new(options)
    builder.io = io = IO::Memory.new
    header = Param.new("X-Name", "sample", "header")
    header.add_tag(Tag.new("unresolved", "", "test"))
    form = Param.new("name", "value", "form")
    form.add_tag(Tag.new("unresolved", "", "test"))
    entry = Endpoint.new("/items", "POST", [
      Param.new("first", "", "file"), form, Param.new("lang", "ko", "cookie"),
      Param.new("mode", "", "flag"), header, Param.new("other", "", "xml"),
      Param.new("second", "", "file"), Param.new("X-Extra", "", "header"),
    ])
    original = entry.to_json
    builder.print([entry])
    io.to_s.lines.map(&.rstrip).should eq([
      "", "POST /items", "  ○ headers:", "    ├── X-Name: sample [unresolved]", "    └── X-Extra",
      "  ○ cookies:", "    └── lang=ko", "  ○ flags: mode", "  ○ body:", "    └── name=value",
      "  ○ file: first, second", "  ○ xml: other",
    ])
    entry.to_json.should eq(original)
  end

  it "renders multipart file params and other unhandled param types" do
    options = {
      "debug"          => YAML::Any.new(false),
      "verbose"        => YAML::Any.new(false),
      "color"          => YAML::Any.new(false),
      "nolog"          => YAML::Any.new(false),
      "output"         => YAML::Any.new(""),
      "include_path"   => YAML::Any.new(false),
      "include_callee" => YAML::Any.new(false),
      "include_techs"  => YAML::Any.new(false),
      "ai_context"     => YAML::Any.new(false),
      "status_codes"   => YAML::Any.new(false),
      "exclude_codes"  => YAML::Any.new(""),
    }
    builder = OutputBuilderCommon.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/upload", "POST")
    endpoint.push_param(Param.new("name", "test", "form"))
    endpoint.push_param(Param.new("avatar", "", "file"))
    endpoint.push_param(Param.new("resume", "", "file"))
    endpoint.push_param(Param.new("payload", "<root/>", "xml"))

    builder.print([endpoint])
    output = builder.io.to_s

    output.should contain("body:")
    output.should contain("name=test")
    output.should contain("file: avatar, resume")
    output.should contain("xml: payload")
  end

  it "does not duplicate body-aliased params into a stray bucket" do
    options = {
      "debug"          => YAML::Any.new(false),
      "verbose"        => YAML::Any.new(false),
      "color"          => YAML::Any.new(false),
      "nolog"          => YAML::Any.new(false),
      "output"         => YAML::Any.new(""),
      "include_path"   => YAML::Any.new(false),
      "include_callee" => YAML::Any.new(false),
      "include_techs"  => YAML::Any.new(false),
      "ai_context"     => YAML::Any.new(false),
      "status_codes"   => YAML::Any.new(false),
      "exclude_codes"  => YAML::Any.new(""),
    }
    builder = OutputBuilderCommon.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/api/data", "POST")
    endpoint.push_param(Param.new("content", "hello", "body"))

    builder.print([endpoint])
    output = builder.io.to_s

    output.should contain("body:")
    output.should contain("\"content\":\"hello\"")
    # "body" request_type is mapped to json, so it should not render a redundant `○ body: content` line
    output.scan(/○ body:/).size.should eq(1)
  end

  it "keeps form params when the same endpoint also carries a JSON body" do
    builder = OutputBuilderCommon.new(plain_options)
    builder.io = IO::Memory.new

    # A handler that reads both (`c.Request.PostFormValue` next to
    # `c.BindJSON`). `bake_endpoint` has one body slot and JSON takes it, so
    # the form fields have to be rendered on their own row or they vanish.
    endpoint = Endpoint.new("/api/submit", "POST")
    endpoint.push_param(Param.new("username", "", "form"))
    endpoint.push_param(Param.new("password", "", "json"))

    builder.print([endpoint])
    output = builder.io.to_s

    output.should contain("○ body: {\"password\":\"\"}")
    output.should contain("○ form:")
    output.should contain("username")
  end

  it "renders the value of a path param" do
    builder = OutputBuilderCommon.new(plain_options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/v1/users/:userId", "GET")
    endpoint.push_param(Param.new("userId", "Integer", "path"))
    endpoint.push_param(Param.new("bare", "", "path"))
    # Giraffe's `%i` names a segment after its own type; "int=int" adds nothing.
    endpoint.push_param(Param.new("int", "int", "path"))

    builder.print([endpoint])
    output = builder.io.to_s

    output.should contain("○ path: userId=Integer, bare, int")
  end

  it "prints one row per distinct tag name" do
    builder = OutputBuilderCommon.new(plain_options)
    builder.io = IO::Memory.new

    # Same name, different tagger: `add_tag` keeps both, and this row shows
    # names only, so without a dedup it reads "graphql-return graphql-return".
    endpoint = Endpoint.new("/graphql", "POST")
    endpoint.add_tag(Tag.new("graphql-return", "User", "js_apollo_analyzer"))
    endpoint.add_tag(Tag.new("graphql-return", "User", "graphql_sdl_analyzer"))

    builder.print([endpoint])
    output = builder.io.to_s

    output.should contain("○ tags: graphql-return")
    output.scan(/graphql-return/).size.should eq(1)
  end

  it "shows the file a callee lives in, not a bare line number" do
    options = plain_options
    options["include_callee"] = YAML::Any.new(true)
    builder = OutputBuilderCommon.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/", "GET")
    endpoint.push_callee(Callee.new("HomeService.build", "src/handlers/home_handler.cr", 7))

    builder.print([endpoint])
    output = builder.io.to_s

    output.should contain("HomeService.build (src/handlers/home_handler.cr:7)")
  end

  it "escapes control characters that came out of the scanned source" do
    builder = OutputBuilderCommon.new(plain_options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/x\e]8;;http://evil.example\aclick\e]8;;\a", "GET")
    endpoint.push_param(Param.new("head\ner", "v", "header"))

    builder.print([endpoint])
    output = builder.io.to_s

    output.should_not contain("\e")
    output.should_not contain("\a")
    output.should contain("\\x1b]8;;http://evil.example\\x07click")
    output.should contain("head\\x0aer: v")
  end

  it "leaves non-ASCII text alone" do
    builder = OutputBuilderCommon.new(plain_options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/사용자/naïve/£cost", "GET")

    builder.print([endpoint])
    output = builder.io.to_s

    output.should contain("/사용자/naïve/£cost")
  end

  it "badges a protocol nothing else on the line shows" do
    builder = OutputBuilderCommon.new(plain_options)
    builder.io = IO::Memory.new

    kafka = Endpoint.new("/user/signedup", "PUBLISH")
    kafka.protocol = "kafka"
    websocket = Endpoint.new("/chat", "SEND")
    websocket.protocol = "ws"
    # `http` is the default and the `cli://` URL already spells out `cli`.
    plain = Endpoint.new("/健康", "GET")
    cli = Endpoint.new("cli://tool/run", "CLI")
    cli.protocol = "cli"

    builder.print([kafka, websocket, plain, cli])
    output = builder.io.to_s

    output.should contain("PUBLISH /user/signedup [kafka]")
    output.should contain("SEND /chat [websocket]")
    output.should contain("GET /健康\n")
    output.should contain("CLI cli://tool/run\n")
  end

  it "marks an endpoint the app calls rather than serves" do
    builder = OutputBuilderCommon.new(plain_options)
    builder.io = IO::Memory.new

    # A Spring Feign / @HttpExchange declarative client, not attack surface.
    client = Endpoint.new("/orders", "GET")
    client.internal = true

    builder.print([client])
    output = builder.io.to_s

    output.should contain("GET /orders [internal]")
  end
end

# Every flag off: the plain builder reads each of these with `[]?`, but the
# specs above spell the full hash out so a new option defaulting to "on"
# cannot silently change what a case is asserting.
private def plain_options
  {
    "debug"          => YAML::Any.new(false),
    "verbose"        => YAML::Any.new(false),
    "color"          => YAML::Any.new(false),
    "nolog"          => YAML::Any.new(false),
    "output"         => YAML::Any.new(""),
    "include_path"   => YAML::Any.new(false),
    "include_callee" => YAML::Any.new(false),
    "include_techs"  => YAML::Any.new(false),
    "ai_context"     => YAML::Any.new(false),
    "status_codes"   => YAML::Any.new(false),
    "exclude_codes"  => YAML::Any.new(""),
  }
end

it "prints all three resolution claims in the plain report (#3567)" do
  options = create_test_options
  options["color"] = YAML::Any.new(false)
  builder = OutputBuilderCommon.new(options)
  builder.io = IO::Memory.new
  ep = Endpoint.new("/guess", "GET")
  ep.resolution = {"prefix" => "unresolved", "handler" => "heuristic", "guard" => "heuristic"}
  builder.print([ep])
  builder.io.to_s.should contain("resolution")
  builder.io.to_s.should contain("prefix unresolved, handler heuristic, guard heuristic")
end

it "prints CODEOWNERS ownership in plain reports when populated" do
  options = create_test_options
  options["color"] = YAML::Any.new(false)
  builder = OutputBuilderCommon.new(options)
  builder.io = IO::Memory.new

  single = Endpoint.new("/billing", "GET")
  single.ownership = [CodeOwnership.new("services/billing/app.py", ["@org/billing", "@alice"], "/services/billing/", ".github/CODEOWNERS")]

  multi = Endpoint.new("/charges", "POST")
  multi.ownership = [
    CodeOwnership.new("routes/api.py", ["@org/platform"], "/routes/", "CODEOWNERS"),
    CodeOwnership.new("handlers/billing.py", ["@org/billing"], "/handlers/", "CODEOWNERS"),
  ]

  builder.print([single, multi])
  output = builder.io.to_s
  output.should contain("○ owners: @org/billing, @alice (services/billing/app.py)")
  output.should contain("├── @org/platform (routes/api.py)")
  output.should contain("└── @org/billing (handlers/billing.py)")
end
