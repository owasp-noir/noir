require "../../spec_helper"
require "../../../src/output_builder/sarif"
require "../../../src/models/endpoint"
require "../../../src/models/passive_scan"
require "../../../src/utils/utils"
require "json"

describe "OutputBuilderSarif" do
  it "print with only endpoints" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderSarif.new(options)
    builder.io = IO::Memory.new

    endpoint = Endpoint.new("/test", "GET")
    endpoint.push_param(Param.new("id", "1", "query"))
    endpoint.push_callee(Callee.new("PetService.find", "app/controllers/pets.cr", 12))
    endpoint.push_callee(Callee.new("AuditLog.record", line: 13))
    context = AIContext.new
    context.push_guard(AIContextEntry.new("auth", "auth", source: "express_auth", description: "Protected by auth middleware"))
    endpoint.ai_context = context
    endpoints = [endpoint]

    builder.print(endpoints)
    output = builder.io.to_s

    # Verify output is valid JSON and follows SARIF schema
    json = JSON.parse(output)
    json["version"].as_s.should eq("2.1.0")
    json["$schema"].as_s.should contain("sarif-schema-2.1.0.json")

    runs = json["runs"].as_a
    runs.size.should eq(1)

    tool = runs[0]["tool"]["driver"]
    tool["name"].as_s.should eq("OWASP Noir")
    tool["version"].as_s.should eq(Noir::VERSION)

    results = runs[0]["results"].as_a
    results.size.should eq(1)
    results[0]["ruleId"].as_s.should eq("endpoint-discovery")
    results[0]["level"].as_s.should eq("note")
    results[0]["message"]["text"].as_s.should contain("GET")
    results[0]["message"]["text"].as_s.should contain("/test")
    results[0]["message"]["text"].as_s.should contain("query: id")
    callees = results[0]["properties"]["noir"]["callees"].as_a
    callees.size.should eq(2)
    callees[0]["name"].as_s.should eq("PetService.find")
    callees[0]["path"].as_s.should eq("app/controllers/pets.cr")
    callees[0]["line"].as_i.should eq(12)
    callees[1]["name"].as_s.should eq("AuditLog.record")
    callees[1].as_h.has_key?("path").should be_false
    callees[1]["line"].as_i.should eq(13)
    ai_context = results[0]["properties"]["noir"]["ai_context"]
    guards = ai_context["guards"].as_a
    guards.size.should eq(1)
    guards[0]["source"].as_s.should eq("express_auth")
    ai_context.as_h.has_key?("sinks").should be_false
    ai_context.as_h.has_key?("callees").should be_false
  end

  it "builds exact result messages for parameters and for none" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderSarif.new(options)
    builder.io = IO::Memory.new

    with_params = Endpoint.new("/test", "GET")
    with_params.push_param(Param.new("id", "1", "query"))
    with_params.push_param(Param.new("token", "abc", "header"))
    without_params = Endpoint.new("/test", "GET")

    builder.print([with_params, without_params])
    results = JSON.parse(builder.io.to_s)["runs"][0]["results"].as_a

    results[0]["message"]["text"].as_s.should eq("GET /test (Parameters: query: id, header: token)")
    results[1]["message"]["text"].as_s.should eq("GET /test")
  end

  it "print with endpoints and passive results" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderSarif.new(options)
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

    # Verify output is valid JSON and contains both endpoints and passive results
    json = JSON.parse(output)
    json["version"].as_s.should eq("2.1.0")

    runs = json["runs"].as_a
    results = runs[0]["results"].as_a
    results.size.should eq(2)

    # Check endpoint result
    endpoint_result = results.find { |r| r["ruleId"].as_s == "endpoint-discovery" }
    endpoint_result = endpoint_result.should_not be_nil
    endpoint_result["level"].as_s.should eq("note")
    endpoint_result["message"]["text"].as_s.should contain("POST")

    # Check passive scan result
    passive_result_item = results.find { |r| r["ruleId"].as_s == "test-rule" }
    passive_result_item = passive_result_item.should_not be_nil
    passive_result_item["level"].as_s.should eq("error")
    # The rule name, not the extract: the extract is the secret itself.
    passive_result_item["message"]["text"].as_s.should eq("Test Rule Name")
    output.should_not contain("test finding")
    passive_result_item["locations"][0]["physicalLocation"]["artifactLocation"]["uri"].as_s.should eq("test.cr")
    passive_result_item["locations"][0]["physicalLocation"]["region"]["startLine"].as_i.should eq(10)

    # Check rules are defined
    rules = runs[0]["tool"]["driver"]["rules"].as_a
    rules.size.should eq(2)
    rule_ids = rules.map(&.["id"].as_s)
    rule_ids.should contain("endpoint-discovery")
    rule_ids.should contain("test-rule")
  end

  it "maps severity levels correctly" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderSarif.new(options)
    builder.io = IO::Memory.new

    endpoints = [] of Endpoint

    # Test different severity levels
    severities = {"critical" => "error", "high" => "error", "medium" => "warning", "low" => "note"}
    passive_results = [] of PassiveScanResult

    severities.each do |severity, _|
      scan_yaml = YAML.parse <<-YAML
        id: test-#{severity}
        info:
          name: "Test #{severity} Rule"
          author: ["test-author"]
          severity: "#{severity}"
          description: "Test Description"
          reference: ["https://example.com"]
        matchers-condition: "or"
        matchers:
          - type: "regex"
            patterns: ["test"]
            condition: "or"
        category: "test"
        techs: ["*"]
        YAML
      passive_scan = PassiveScan.new(scan_yaml)
      passive_results << PassiveScanResult.new(
        passive_scan,
        "test.cr",
        10,
        "test finding"
      )
    end

    builder.print(endpoints, passive_results)
    output = builder.io.to_s

    json = JSON.parse(output)
    runs = json["runs"].as_a
    results = runs[0]["results"].as_a

    severities.each do |severity, expected_level|
      result = results.find { |r| r["ruleId"].as_s == "test-#{severity}" }
      result = result.should_not be_nil
      result["level"].as_s.should eq(expected_level)
    end
  end

  it "percent-encodes file paths in artifactLocation.uri" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderSarif.new(options)
    builder.io = IO::Memory.new

    # Written raw these read as a broken URI, a `#frag?q.go` fragment+query,
    # an escaped space instead of the literal `%20`, and a `C:` scheme.
    paths = ["sar/d1/a b.go", "sar/d2/x#frag?q.go", "sar/d3/a%20b.go", "a:b/(x)@y.go", "C:/src/main.go"]
    endpoints = paths.map_with_index do |path, i|
      Endpoint.new("/e#{i}", "GET", Details.new(PathInfo.new(path, 1)))
    end

    builder.print(endpoints)
    results = JSON.parse(builder.io.to_s)["runs"][0]["results"].as_a
    uris = results.map(&.["locations"][0]["physicalLocation"]["artifactLocation"]["uri"].as_s)

    uris.should eq(["sar/d1/a%20b.go", "sar/d2/x%23frag%3Fq.go", "sar/d3/a%2520b.go", "a%3Ab/(x)@y.go", "file:///C:/src/main.go"])
    uris.each { |uri| URI.decode(uri.lchop("file:///")).should eq(paths[uris.index!(uri)]) }
  end

  it "gives each file one URI shape and names the relative base" do
    options = {
      "debug"   => YAML::Any.new(false),
      "verbose" => YAML::Any.new(false),
      "color"   => YAML::Any.new(false),
      "nolog"   => YAML::Any.new(false),
      "output"  => YAML::Any.new(""),
    }
    builder = OutputBuilderSarif.new(options)
    builder.io = IO::Memory.new

    # `-b .`, `-b $PWD`, `-b ./app/..`, and paths outside the working directory.
    paths = ["./app/app.py", File.join(Dir.current, "app/app.py"), "./app/../app/app.py", "/srv/other/app.py", "../other/app.py"]
    endpoints = paths.map_with_index do |path, i|
      Endpoint.new("/e#{i}", "GET", Details.new(PathInfo.new(path, 1)))
    end

    builder.print(endpoints)
    run = JSON.parse(builder.io.to_s)["runs"][0]
    locations = run["results"].as_a.map(&.["locations"][0]["physicalLocation"]["artifactLocation"])

    uris = locations.map(&.["uri"].as_s)
    uris[0, 4].should eq(["app/app.py", "app/app.py", "app/app.py", "file:///srv/other/app.py"])
    uris[4].should start_with("file:///")
    uris[4].should end_with("/other/app.py")
    locations.map(&.["uriBaseId"]?.try(&.as_s)).should eq(["%SRCROOT%", "%SRCROOT%", "%SRCROOT%", nil, nil])
    # `file:///C:/…` on Windows, `file:///home/…` elsewhere.
    base = run["originalUriBaseIds"]["%SRCROOT%"]["uri"].as_s
    URI.decode(base).should eq("file:///#{Path.new(Dir.current).to_posix.to_s.lchop('/')}/")
  end
end
