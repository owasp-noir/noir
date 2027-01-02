require "../../spec_helper"
require "../../../src/output_builder/diff"
require "../../../src/models/endpoint"
require "../../../src/models/noir"
require "../../../src/utils/utils"

describe "OutputBuilderDiff" do
  describe "diff" do
    it "correctly identifies added endpoints" do
      options = {
        "debug"   => YAML::Any.new(false),
        "verbose" => YAML::Any.new(false),
        "color"   => YAML::Any.new(false),
        "nolog"   => YAML::Any.new(false),
        "output"  => YAML::Any.new(""),
      }
      builder = OutputBuilderDiff.new(options)

      new_endpoints = [
        Endpoint.new("/test", "GET"),
        Endpoint.new("/api/users", "POST"),
      ]
      old_endpoints = [
        Endpoint.new("/test", "GET"),
      ]

      result = builder.diff(new_endpoints, old_endpoints)

      result[:added].size.should eq(1)
      result[:added][0].url.should eq("/api/users")
      result[:added][0].method.should eq("POST")
      result[:removed].size.should eq(0)
      result[:changed].size.should eq(0)
    end

    it "correctly identifies removed endpoints" do
      options = {
        "debug"   => YAML::Any.new(false),
        "verbose" => YAML::Any.new(false),
        "color"   => YAML::Any.new(false),
        "nolog"   => YAML::Any.new(false),
        "output"  => YAML::Any.new(""),
      }
      builder = OutputBuilderDiff.new(options)

      new_endpoints = [
        Endpoint.new("/test", "GET"),
      ]
      old_endpoints = [
        Endpoint.new("/test", "GET"),
        Endpoint.new("/api/users", "POST"),
      ]

      result = builder.diff(new_endpoints, old_endpoints)

      result[:added].size.should eq(0)
      result[:removed].size.should eq(1)
      result[:removed][0].url.should eq("/api/users")
      result[:removed][0].method.should eq("POST")
      result[:changed].size.should eq(0)
    end

    it "correctly identifies changed endpoints" do
      options = {
        "debug"   => YAML::Any.new(false),
        "verbose" => YAML::Any.new(false),
        "color"   => YAML::Any.new(false),
        "nolog"   => YAML::Any.new(false),
        "output"  => YAML::Any.new(""),
      }
      builder = OutputBuilderDiff.new(options)

      new_endpoint = Endpoint.new("/test", "GET")
      new_endpoint.push_param(Param.new("id", "1", "query"))

      old_endpoint = Endpoint.new("/test", "GET")
      # No params in old endpoint

      result = builder.diff([new_endpoint], [old_endpoint])

      result[:added].size.should eq(0)
      result[:removed].size.should eq(0)
      result[:changed].size.should eq(1)
      result[:changed][0].url.should eq("/test")
      result[:changes].size.should eq(1)
      result[:changes][0].params_added.map { |p| {p.name, p.param_type} }.should eq([{"id", "query"}])
      result[:changes][0].params_removed.should be_empty
    end

    it "pairs each handler once when the same route has multiple variants" do
      builder = OutputBuilderDiff.new(create_test_options)
      plain = Endpoint.new("/reset", "GET")
      ticket = Endpoint.new("/reset", "GET", [Param.new("ticket", "", "query")])
      relink = Endpoint.new("/reset", "GET", [Param.new("relink", "", "query")])
      before = [plain, ticket]

      OutputBuilderDiff.gate_counts(builder.diff(before.reverse, before)).values.sum.should eq(0)

      removed = builder.diff([ticket], before)
      removed[:removed].should eq([plain])
      removed[:changed].should be_empty

      added = builder.diff([relink, ticket, plain], before)
      added[:added].should eq([relink])
      added[:changed].should be_empty

      edited = builder.diff([relink, plain], before)
      edited[:changed].should eq([relink])
      edited[:changes].first.params_removed.map(&.name).should eq(["ticket"])
    end

    it "does not report a route whose params differ only in value" do
      builder = OutputBuilderDiff.new(create_test_options)

      new_endpoint = Endpoint.new("/test", "GET")
      new_endpoint.push_param(Param.new("id", "2", "query"))
      old_endpoint = Endpoint.new("/test", "GET")
      old_endpoint.push_param(Param.new("id", "1", "query"))

      result = builder.diff([new_endpoint], [old_endpoint])

      result[:changed].should be_empty
      result[:changes].should be_empty
    end

    # Like `handler`, the mark says how a route was read, not what a scanner
    # would send to it (#3567).
    it "does not report a route whose resolution mark alone changed" do
      builder = OutputBuilderDiff.new(create_test_options)

      new_endpoint = Endpoint.new("/status", "GET")
      new_endpoint.resolution = {"prefix" => Endpoint::RESOLUTION_UNRESOLVED}

      result = builder.diff([new_endpoint], [Endpoint.new("/status", "GET")])

      result[:changed].should be_empty
    end

    it "matches params by name and request type, so body and json are one param" do
      builder = OutputBuilderDiff.new(create_test_options)

      new_endpoint = Endpoint.new("/test", "POST")
      new_endpoint.push_param(Param.new("name", "", "json"))
      new_endpoint.push_param(Param.new("id", "", "header"))
      old_endpoint = Endpoint.new("/test", "POST")
      old_endpoint.push_param(Param.new("name", "", "body"))
      old_endpoint.push_param(Param.new("id", "", "query"))

      change = builder.diff([new_endpoint], [old_endpoint])[:changes].first

      change.params_added.map { |p| {p.name, p.param_type} }.should eq([{"id", "header"}])
      change.params_removed.map { |p| {p.name, p.param_type} }.should eq([{"id", "query"}])
    end

    it "flags a route that lost its auth tag" do
      builder = OutputBuilderDiff.new(create_test_options)

      new_endpoint = Endpoint.new("/admin", "GET")
      new_endpoint.add_tag(Tag.new("cors", "", "cors"))
      old_endpoint = Endpoint.new("/admin", "GET")
      old_endpoint.add_tag(Tag.new("auth", "Protected by login_required", "flask_auth"))

      change = builder.diff([new_endpoint], [old_endpoint])[:changes].first

      change.auth_removed?.should be_true
      change.tags_removed.should eq(["auth"])
      change.tags_added.should eq(["cors"])
    end

    it "ignores a tag that moved between taggers under the same name" do
      builder = OutputBuilderDiff.new(create_test_options)

      new_endpoint = Endpoint.new("/admin", "GET")
      new_endpoint.add_tag(Tag.new("auth", "", "python_misc_auth"))
      old_endpoint = Endpoint.new("/admin", "GET")
      old_endpoint.add_tag(Tag.new("auth", "", "flask_auth"))

      builder.diff([new_endpoint], [old_endpoint])[:changed].should be_empty
    end

    it "handles empty endpoint arrays" do
      options = {
        "debug"   => YAML::Any.new(false),
        "verbose" => YAML::Any.new(false),
        "color"   => YAML::Any.new(false),
        "nolog"   => YAML::Any.new(false),
        "output"  => YAML::Any.new(""),
      }
      builder = OutputBuilderDiff.new(options)

      result = builder.diff([] of Endpoint, [] of Endpoint)

      result[:added].size.should eq(0)
      result[:removed].size.should eq(0)
      result[:changed].size.should eq(0)
    end

    it "matches endpoints by url and method combination" do
      options = {
        "debug"   => YAML::Any.new(false),
        "verbose" => YAML::Any.new(false),
        "color"   => YAML::Any.new(false),
        "nolog"   => YAML::Any.new(false),
        "output"  => YAML::Any.new(""),
      }
      builder = OutputBuilderDiff.new(options)

      new_endpoints = [
        Endpoint.new("/test", "GET"),
        Endpoint.new("/test", "POST"),
      ]
      old_endpoints = [
        Endpoint.new("/test", "GET"),
      ]

      result = builder.diff(new_endpoints, old_endpoints)

      # POST /test should be added, GET /test should be unchanged
      result[:added].size.should eq(1)
      result[:added][0].method.should eq("POST")
      result[:removed].size.should eq(0)
      result[:changed].size.should eq(0)
    end
  end

  # `diff` itself has no emptiness gate — the `.size > 0` -> `!.empty?`
  # conversion (#1121) lives in `print` and `generate_toml_from_diff`,
  # which skip a section entirely when its bucket is empty. Assert on the
  # rendered output so the gate is what's actually covered.
  describe "section gating" do
    it "says there is nothing to report when every bucket is empty" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new

      endpoints = [
        Endpoint.new("/test", "GET"),
        Endpoint.new("/api/users", "POST"),
      ]
      diff_app = NoirRunner.new(create_test_options)
      diff_app.endpoints.concat(endpoints)

      builder.print(builder.diff(endpoints, diff_app.endpoints))

      builder.io.to_s.should eq("No endpoint was added, removed or changed.\n")
    end

    it "does not open a report with a blank line when the first section is not Added" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new

      diff_app = NoirRunner.new(create_test_options)
      diff_app.endpoints << Endpoint.new("/gone", "GET")
      builder.print(builder.diff([] of Endpoint, diff_app.endpoints))

      builder.io.to_s.should start_with("─")
      builder.io.to_s.should contain("Removed (1)")
    end

    it "renders only the sections whose bucket is populated" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new

      diff_app = NoirRunner.new(create_test_options)
      diff_app.endpoints << Endpoint.new("/test", "GET")

      # POST /api/users is new, GET /test is gone, nothing changed in place.
      builder.print_toml(builder.diff([Endpoint.new("/api/users", "POST")], diff_app.endpoints))

      output = builder.io.to_s
      output.should contain("[added]")
      output.should contain("[removed]")
      output.should_not contain("[changed]")
    end

    it "quotes a metadata key that is not a bare TOML key" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new

      # This builder used to emit keys raw, so a key containing a dot would be
      # read as a dotted table path (`path.permissions` -> [path].permissions)
      # and corrupt the document. Endpoint field names are all bare-safe, but
      # `metadata` keys come from analyzers, so the quoting has to be here.
      endpoint = Endpoint.new("content://com.example/items", "GET")
      endpoint.protocol = "android-provider"
      endpoint.metadata = {"path.permissions" => "read"}

      builder.print_toml(builder.diff([endpoint], [] of Endpoint))
      output = builder.io.to_s

      output.should contain(%("path.permissions" = "read"))
      output.should_not contain(%(path.permissions = "read"))
    end
  end

  describe "machine format output byte 0" do
    it "does not start json diff with a leading newline" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new

      endpoints = [Endpoint.new("/test", "GET")]
      diff_app = NoirRunner.new(create_test_options)

      builder.print_json(builder.diff(endpoints, diff_app.endpoints))
      output = builder.io.to_s

      output[0].should eq('{')
      output.should_not start_with("\n")
    end

    it "does not start yaml diff with a leading newline" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new

      endpoints = [Endpoint.new("/test", "GET")]
      diff_app = NoirRunner.new(create_test_options)

      builder.print_yaml(builder.diff(endpoints, diff_app.endpoints))
      output = builder.io.to_s

      output.should_not start_with("\n")
      (output.starts_with?("---") || output.starts_with?("added:")).should be_true
    end

    it "does not start toml diff with a leading newline" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new

      endpoints = [Endpoint.new("/test", "GET")]
      diff_app = NoirRunner.new(create_test_options)

      builder.print_toml(builder.diff(endpoints, diff_app.endpoints))
      output = builder.io.to_s

      output[0].should eq('[')
      output.should_not start_with("\n")
    end
  end

  describe "request schema changes" do
    ["python/fastapi_request_diff", "specification/oas3_request_diff"].each do |fixture|
      it "reports a schema-only change once in #{fixture}" do
        scan = ->(side : String) do
          options = create_test_options
          path = File.expand_path("../../functional_test/fixtures/#{fixture}/#{side}", __DIR__)
          options["base"] = YAML::Any.new([YAML::Any.new(path)])
          runner = NoirRunner.new(options)
          runner.detect
          runner.analyze
          runner.analyzer_failures.should be_empty
          runner
        end
        old = scan.call("before")
        new = scan.call("after")
        result = new.diff(old)
        result[:added].should be_empty
        result[:removed].should be_empty
        result[:changed].map(&.url).should eq(["/reports"])
        result[:changes].size.should eq(1)
        change = result[:changes].first
        change.params_added.should be_empty
        change.params_removed.should be_empty
        change.schema_changes.size.should eq(1)
        field = change.schema_changes.first
        field.name.should eq("locale")
        field.param_type.should eq("json")
        field.before.not_nil!.required.should be_false
        field.after.not_nil!.required.should be_true
        OutputBuilderDiff.gate_counts(result)["breaking"].should eq(1)
        OutputBuilderDiff.gate_counts(old.diff(new))["breaking"].should eq(0)
      ensure
        CodeLocator.instance.clear_all
      end
    end

    it "preserves typed enum choices in reports and escapes table delimiters" do
      before = Param.new("size|code", "", "query")
      before.schema = ParamSchema.new("integer", enum_values: [1_i64, 2_i64] of ParamSchema::Scalar)
      before.required = false
      after = before
      after.schema = ParamSchema.new("integer", enum_values: [1_i64] of ParamSchema::Scalar)
      old = Endpoint.new("/orders", "GET", [before])
      new = Endpoint.new("/orders", "GET", [after])
      options = create_test_options
      options["color"] = YAML::Any.new(false)
      builder = OutputBuilderDiff.new(options)
      result = builder.diff([new], [old])
      builder.io = IO::Memory.new
      builder.print_json(result)
      record = JSON.parse(builder.io.to_s)["changes"][0]
      field = record["schema_changes"][0]
      field["classification"].should eq("breaking")
      field["before"]["enum"].as_a.map(&.as_i).should eq([1, 2])
      field["after"]["enum"].as_a.map(&.as_i).should eq([1])
      OutputBuilderDiff::Change.from_json(record.to_json).breaking?.should be_true

      builder.io = IO::Memory.new
      builder.print(result)
      builder.io.to_s.should contain("! breaking query: size|code (integer, optional, enum [1,2] → integer, optional, enum [1])")
      builder.io = IO::Memory.new
      builder.print_markdown(result)
      builder.io.to_s.should contain("| 0 | 0 | 1 | 0 | 0 | 1 |")
      builder.io.to_s.should contain("**breaking** `query: size\\|code (integer, optional, enum [1,2] → integer, optional, enum [1])`")
      builder.io = IO::Memory.new
      builder.print_sarif(result)
      finding = JSON.parse(builder.io.to_s)["runs"][0]["results"][0]
      finding["ruleId"].should eq("diff-request-breaking")
      finding["level"].should eq("warning")
      builder.io = IO::Memory.new
      builder.print_yaml(result)
      YAML.parse(builder.io.to_s)["changes"][0]["schema_changes"][0]["before"]["enum"][1].as_i.should eq(2)
      builder.io = IO::Memory.new
      builder.print_toml(result)
      builder.io.to_s.should contain("schema_changes")
    end

    it "counts a route once across multiple breaks and retains parameter, tag and access changes" do
      old = Endpoint.new("/orders", "POST")
      old.add_tag(Tag.new("auth", "", "spring_auth", "App.java", 2, [Access::Clause.new([Access::Atom.new(:role, "ADMIN")], "admin")]))
      new = Endpoint.new("/orders", "POST")
      %w[locale currency].each do |name|
        param = Param.new(name, "", "json")
        param.required = true
        new.push_param(param)
      end
      result = OutputBuilderDiff.new(create_test_options).diff([new], [old])
      result[:changes].size.should eq(1)
      change = result[:changes].first
      change.params_added.map(&.name).should eq(%w[locale currency])
      change.tags_removed.should eq(["auth"])
      change.access_widened.size.should eq(1)
      change.schema_changes.count(&.breaking?).should eq(2)
      OutputBuilderDiff.gate_counts(result)["breaking"].should eq(1)
    end
  end

  describe "change details in the rendered report" do
    it "lists what changed under a changed endpoint in the text report" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new

      old_endpoint = Endpoint.new("/admin", "GET")
      old_endpoint.push_param(Param.new("token", "", "header"))
      old_endpoint.add_tag(Tag.new("auth", "", "flask_auth"))
      diff_app = NoirRunner.new(create_test_options)
      diff_app.endpoints << old_endpoint

      new_endpoint = Endpoint.new("/admin", "GET")
      new_endpoint.push_param(Param.new("q", "", "query"))
      builder.print(builder.diff([new_endpoint], diff_app.endpoints))
      output = builder.io.to_s

      output.should contain("Changed (1)")
      output.should contain("! auth tag removed")
      output.should contain("+ query: q")
      output.should contain("- header: token")
      # The auth row already says it; a second `- tag: auth` is noise.
      output.should_not contain("- tag: auth")
    end

    it "emits the change records next to the endpoints in json" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new

      diff_app = NoirRunner.new(create_test_options)
      diff_app.endpoints << Endpoint.new("/a", "GET")
      new_endpoint = Endpoint.new("/a", "GET")
      new_endpoint.push_param(Param.new("id", "", "path"))

      builder.print_json(builder.diff([new_endpoint], diff_app.endpoints))
      json = JSON.parse(builder.io.to_s)

      json["changed"].as_a.size.should eq(1)
      change = json["changes"].as_a.first
      change["url"].should eq("/a")
      change["params_added"].as_a.first["name"].should eq("id")
      change["auth_removed"].as_bool.should be_false
      change.as_h.has_key?("schema_changes").should be_false
      change.as_h.has_key?("access_widened").should be_false
      change.as_h.has_key?("access_unverified").should be_false
      OutputBuilderDiff::Change.from_json(change.to_json).access_widened.should be_empty
    end

    it "names change records as change tables in toml" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new

      diff_app = NoirRunner.new(create_test_options)
      diff_app.endpoints << Endpoint.new("/a", "GET")
      new_endpoint = Endpoint.new("/a", "GET")
      new_endpoint.push_param(Param.new("id", "", "query"))

      builder.print_toml(builder.diff([new_endpoint], diff_app.endpoints))
      output = builder.io.to_s

      output.should contain("[[changed.endpoint]]")
      output.should contain("[[changes.change]]")
    end
  end

  describe "pull request formats" do
    # new: GET /profile lost auth, POST /new added, GET /search gained `q`;
    # old: DELETE /gone removed.
    fixture = -> do
      old_profile = Endpoint.new("/profile", "GET", Details.new(PathInfo.new("app.py", 14)))
      old_profile.add_tag(Tag.new("auth", "", "flask_auth"))
      old_endpoints = [old_profile, Endpoint.new("/search", "GET"), Endpoint.new("/gone", "DELETE")]

      new_search = Endpoint.new("/search", "GET", Details.new(PathInfo.new("app.py", 20)))
      new_search.push_param(Param.new("q", "", "query"))
      new_added = Endpoint.new("/new|pipe", "POST", Details.new(PathInfo.new("app.py", 30)))
      new_added.push_param(Param.new("x", "", "form"))
      new_endpoints = [Endpoint.new("/profile", "GET", Details.new(PathInfo.new("app.py", 14))), new_search, new_added]

      OutputBuilderDiff.new(create_test_options).diff(new_endpoints, old_endpoints)
    end

    it "counts each --fail-on category" do
      counts = OutputBuilderDiff.gate_counts(fixture.call)
      counts.should eq({"added" => 1, "removed" => 1, "changed" => 2, "auth-removed" => 1, "access-widened" => 1, "breaking" => 0})
    end

    it "renders a markdown summary with the lost-auth routes first" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new
      builder.print_markdown(fixture.call)
      output = builder.io.to_s

      output.should contain("| Added | Removed | Changed | Auth removed | Access widened |")
      output.should contain("| 1 | 1 | 2 | 1 | 1 |")
      output.index!("Auth removed").should be < output.index!("### Added")
      output.should contain("| `GET /profile` | app.py:14 |")
      # A pipe in a route must not split the table row.
      output.should contain("`POST /new\\|pipe`")
      output.should contain("| `POST /new\\|pipe` | `x (form)` | app.py:30 |")
      output.should contain("| `DELETE /gone` | - |")
      output.should contain("added `q (query)`")
    end

    it "says so when nothing changed" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new
      builder.print_markdown(builder.diff([Endpoint.new("/a", "GET")], [Endpoint.new("/a", "GET")]))

      builder.io.to_s.should contain("No endpoint was added, removed or changed.")
      builder.io.to_s.should_not contain("| Added |")
      builder.io.to_s.should_not contain("Access widened")
    end

    it "annotates only the new surface in sarif" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new
      builder.print_sarif(fixture.call)
      run = JSON.parse(builder.io.to_s)["runs"][0]

      results = run["results"].as_a.map { |r| {r["ruleId"].as_s, r["level"].as_s} }
      results.should eq([
        {"diff-endpoint-added", "note"},
        {"diff-auth-removed", "warning"},
        {"diff-access-widened", "warning"},
        {"diff-params-added", "note"},
      ])
      # DELETE /gone has no line left in the reviewed tree to point at.
      run["results"].as_a.none? { |r| r["message"]["text"].as_s.includes?("/gone") }.should be_true
      run["results"][1]["locations"][0]["physicalLocation"]["region"]["startLine"].should eq(14)
    end

    it "marks the sarif run unsuccessful when either scan lost an analyzer" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new
      builder.analyzer_failures = [AnalyzerFailure.new("python_flask", "boom")]
      builder.print_sarif(fixture.call)

      JSON.parse(builder.io.to_s)["runs"][0]["invocations"][0]["executionSuccessful"].as_bool.should be_false
    end

    # Without them a parse failure on the new side reads as a real removal.
    it "carries analyzer failures under `errors` in json, yaml, toml and markdown" do
      failures = [AnalyzerFailure.new("oas3", "bad spec")]
      outputs = {} of String => String
      {"json", "yaml", "toml", "markdown"}.each do |format|
        builder = OutputBuilderDiff.new(create_test_options)
        builder.io = IO::Memory.new
        builder.analyzer_failures = failures
        result = builder.diff([] of Endpoint, [Endpoint.new("/z", "GET")])
        case format
        when "json" then builder.print_json(result)
        when "yaml" then builder.print_yaml(result)
        when "toml" then builder.print_toml(result)
        else             builder.print_markdown(result)
        end
        outputs[format] = builder.io.to_s
      end

      JSON.parse(outputs["json"])["errors"].should eq(JSON.parse(%([{"tech":"oas3","message":"bad spec"}])))
      YAML.parse(outputs["yaml"])["errors"][0]["tech"].as_s.should eq("oas3")
      outputs["toml"].should contain("[[errors]]\ntech = \"oas3\"\nmessage = \"bad spec\"")
      outputs["markdown"].should contain("| `oas3` | bad spec |")
    end

    it "keeps an empty `errors` in json when every analyzer ran" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new
      builder.print_json(fixture.call)

      JSON.parse(builder.io.to_s)["errors"].as_a.should be_empty
    end
  end

  describe "access requirements" do
    admin = Access::Atom.new(:role, "ADMIN")
    user = Access::Atom.new(:role, "USER")
    opaque = Access::Atom.new(:unresolved, "@acl.check(#id)")
    guarded = ->(requires : Array(Access::Clause)) do
      endpoint = Endpoint.new("/admin", "DELETE", Details.new(PathInfo.new("New.java", 30)))
      endpoint.add_tag(Tag.new("auth", "Protected by Spring @PreAuthorize", "spring_auth", "New.java", 29, requires))
      endpoint
    end
    old_admin = Access::Clause.new([admin], "@PreAuthorize(\"hasRole('ADMIN')\")", "Old.java", 29)
    old_opaque = Access::Clause.new([opaque], "@PreAuthorize(\"@acl.check(#id)\")", "Old.java", 28)

    it "reports a route whose tag names are unchanged but whose requirement widened" do
      old = guarded.call([old_admin, old_opaque])
      new = guarded.call([Access::Clause.new([admin, user], "@PreAuthorize(\"hasAnyRole('ADMIN','USER')\")", "New.java", 29),
                          Access::Clause.new([opaque], "s", "New.java", 28)])
      result = OutputBuilderDiff.new(create_test_options).diff([new], [old])

      result[:changed].should eq([new])
      change = result[:changes].first
      change.tags_added.should be_empty
      change.tags_removed.should be_empty
      change.auth_removed?.should be_false
      change.access_widened.should eq([old_admin])
      change.access_unverified.should be_empty
      OutputBuilderDiff.gate_counts(result)["access-widened"].should eq(1)
    end

    it "reports a changed unread check as unverified without counting it as widened" do
      old = guarded.call([old_opaque])
      new = guarded.call([Access::Clause.new([Access::Atom.new(:unresolved, "@acl.owns(#id)")], "s")])
      result = OutputBuilderDiff.new(create_test_options).diff([new], [old])

      result[:changes].first.access_unverified.should eq([old_opaque])
      result[:changes].first.access_widened.should be_empty
      OutputBuilderDiff.gate_counts(result)["access-widened"].should eq(0)
    end

    it "counts a dropped unread check as widened" do
      result = OutputBuilderDiff.new(create_test_options).diff([guarded.call([old_admin])], [guarded.call([old_admin, old_opaque])])
      result[:changes].first.access_widened.should eq([old_opaque])
    end

    it "reads an unmigrated guard tag whose description changed as unverified" do
      old = Endpoint.new("/admin", "GET")
      old.add_tag(Tag.new("auth", "Protected by login_required", "flask_auth"))
      new = Endpoint.new("/admin", "GET")
      new.add_tag(Tag.new("auth", "Protected by admin_required", "flask_auth"))
      result = OutputBuilderDiff.new(create_test_options).diff([new], [old])

      result[:changed].should eq([new])
      result[:changes].first.access_unverified.map(&.source).should eq(["Protected by login_required"])
      result[:changes].first.access_widened.should be_empty
    end

    it "does not report a guard that only moved" do
      moved = Access::Clause.new([admin], "@Secured(\"ROLE_ADMIN\")", "New.java", 90)
      OutputBuilderDiff.new(create_test_options).diff([guarded.call([moved])], [guarded.call([old_admin])])[:changed].should be_empty
    end

    it "renders widened and unverified clauses in every format" do
      old = guarded.call([old_admin, old_opaque])
      new = guarded.call([Access::Clause.new([admin, user], "s"), Access::Clause.new([Access::Atom.new(:unresolved, "@acl.owns(#id)")], "s")])
      result = OutputBuilderDiff.new(create_test_options).diff([new], [old])
      render = ->(format : String) do
        options = create_test_options
        options["color"] = YAML::Any.new(false)
        builder = OutputBuilderDiff.new(options)
        builder.io = IO::Memory.new
        case format
        when "plain"    then builder.print(result)
        when "json"     then builder.print_json(result)
        when "yaml"     then builder.print_yaml(result)
        when "toml"     then builder.print_toml(result)
        when "markdown" then builder.print_markdown(result)
        else                 builder.print_sarif(result)
        end
        builder.io.to_s
      end

      render.call("plain").should contain(<<-TEXT)
          ! access widened: no longer requires role:ADMIN, from @PreAuthorize("hasRole('ADMIN')") (Old.java:29)
            now requires: (role:ADMIN | role:USER) & unresolved
          ~ access check changed: @PreAuthorize("@acl.check(#id)") (Old.java:28)
        TEXT
      json = JSON.parse(render.call("json"))["changes"][0]
      json["access_widened"][0]["any_of"][0]["value"].should eq("ADMIN")
      json["access_widened"][0]["line"].should eq(29)
      json["access_unverified"][0]["source"].should eq("@PreAuthorize(\"@acl.check(#id)\")")
      YAML.parse(render.call("yaml"))["changes"][0]["access_widened"][0]["path"].should eq("Old.java")
      render.call("toml").should contain("access_widened")

      markdown = render.call("markdown")
      markdown.should contain("### :warning: Access widened")
      markdown.should contain("| `DELETE /admin` | `role:ADMIN` | @PreAuthorize(\"hasRole('ADMIN')\") (Old.java:29) | `(role:ADMIN \\| role:USER) & unresolved` |")
      markdown.should contain("**access widened**: no longer requires `role:ADMIN`<br>access check changed: `@PreAuthorize(\"@acl.check(#id)\")`")

      results = JSON.parse(render.call("sarif"))["runs"][0]["results"].as_a.map { |r| {r["ruleId"].as_s, r["level"].as_s} }
      results.should eq([{"diff-access-widened", "warning"}, {"diff-access-unverified", "note"}])
    end

    it "keeps the sarif rule list when no requirement changed" do
      builder = OutputBuilderDiff.new(create_test_options)
      builder.io = IO::Memory.new
      new = Endpoint.new("/a", "GET")
      new.push_param(Param.new("q", "", "query"))
      builder.print_sarif(builder.diff([new], [Endpoint.new("/a", "GET")]))

      rules = JSON.parse(builder.io.to_s)["runs"][0]["tool"]["driver"]["rules"].as_a.map(&.["id"].as_s)
      rules.should eq(["diff-endpoint-added", "diff-params-added", "diff-auth-removed"])
    end
  end

  describe "CODEOWNERS ownership" do
    it "does not report a route as changed when only ownership differs" do
      builder = OutputBuilderDiff.new(create_test_options)

      old_endpoint = Endpoint.new("/billing", "GET")
      old_endpoint.ownership = [CodeOwnership.new("services/billing/app.py", ["@org/old"], "/services/billing/", ".github/CODEOWNERS")]
      new_endpoint = Endpoint.new("/billing", "GET")
      new_endpoint.ownership = [CodeOwnership.new("services/billing/app.py", ["@org/new"], "/services/billing/", ".github/CODEOWNERS")]

      result = builder.diff([new_endpoint], [old_endpoint])
      result[:added].should be_empty
      result[:removed].should be_empty
      result[:changed].should be_empty
      OutputBuilderDiff.gate_counts(result).values.sum.should eq(0)
    end

    it "shows owners and matched paths in JSON and Markdown diff reports, preserving baseline owners for removed routes" do
      options = create_test_options
      options["color"] = YAML::Any.new(false)
      builder = OutputBuilderDiff.new(options)

      added = Endpoint.new("/invoices", "POST", Details.new(PathInfo.new("services/billing/app.py", 10)))
      added.ownership = [
        CodeOwnership.new("services/billing/app.py", ["@org/billing", "@alice"], "/services/billing/", ".github/CODEOWNERS"),
        CodeOwnership.new("openapi/billing.yaml", ["@org/docs"], "/openapi/", ".github/CODEOWNERS"),
      ]

      unowned_added = Endpoint.new("/generated", "GET", Details.new(PathInfo.new("services/generated/app.py", 5)))

      removed = Endpoint.new("/legacy", "DELETE", Details.new(PathInfo.new("services/legacy/old|file.py", 7)))
      removed.ownership = [
        CodeOwnership.new("services/legacy/old|file.py", ["@org/legacy"], "/services/legacy/", ".github/CODEOWNERS"),
      ]

      old_changed = Endpoint.new("/admin", "GET", Details.new(PathInfo.new("services/admin/app.py", 3)))
      old_changed.add_tag(Tag.new("auth", "Protected by login_required", "flask_auth"))
      old_changed.ownership = [CodeOwnership.new("services/admin/app.py", ["@org/old-sec"], "/services/admin/", ".github/CODEOWNERS")]

      new_changed = Endpoint.new("/admin", "GET", Details.new(PathInfo.new("services/admin/app.py", 3)))
      new_changed.ownership = [CodeOwnership.new("services/admin/app.py", ["@org/sec"], "/services/admin/", ".github/CODEOWNERS")]

      result = builder.diff([added, unowned_added, new_changed], [removed, old_changed])

      builder.io = IO::Memory.new
      builder.print_json(result)
      json = JSON.parse(builder.io.to_s)
      json["added"][0]["ownership"].as_a.size.should eq(2)
      json["added"][0]["ownership"][0]["path"].should eq("services/billing/app.py")
      json["added"][0]["ownership"][0]["owners"].as_a.map(&.as_s).should eq(["@org/billing", "@alice"])
      json["added"][0]["ownership"][1]["path"].should eq("openapi/billing.yaml")
      json["added"][0]["ownership"][1]["owners"].as_a.map(&.as_s).should eq(["@org/docs"])
      json["added"][1]["ownership"]?.should be_nil
      json["removed"][0]["ownership"][0]["owners"].as_a.map(&.as_s).should eq(["@org/legacy"])
      json["removed"][0]["ownership"][0]["path"].should eq("services/legacy/old|file.py")
      json["changed"][0]["ownership"][0]["owners"].as_a.map(&.as_s).should eq(["@org/sec"])

      builder.io = IO::Memory.new
      builder.print_markdown(result)
      markdown = builder.io.to_s
      markdown.should contain("| Endpoint | Location | Owners |")
      markdown.should contain("| Endpoint | Params | Location | Owners |")
      markdown.should contain("| Endpoint | Change | Location | Owners |")
      markdown.should contain("`@org/billing`, `@alice` (`services/billing/app.py`)<br>`@org/docs` (`openapi/billing.yaml`)")
      markdown.should contain("| `GET /generated` | - | services/generated/app.py:5 | - |")
      markdown.should contain("`@org/legacy` (`services/legacy/old\\|file.py`)")
      markdown.should contain("`@org/sec` (`services/admin/app.py`)")
    end

    it "omits the Owners column in Markdown diffs when no endpoint has ownership" do
      builder = OutputBuilderDiff.new(create_test_options)
      result = builder.diff([Endpoint.new("/new", "GET")], [Endpoint.new("/old", "GET")])

      builder.io = IO::Memory.new
      builder.print_markdown(result)
      markdown = builder.io.to_s
      markdown.should_not contain("| Owners |")
    end
  end
end
