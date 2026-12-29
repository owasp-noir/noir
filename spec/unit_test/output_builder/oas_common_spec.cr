require "../../spec_helper"
require "../../../src/output_builder/oas2"
require "../../../src/output_builder/oas3"

private struct OasCommonTestHelper
  include OutputBuilderOasCommon

  def test_normalize_oas_path(raw_url : String, declared_path_params : Array(String) = [] of String,
                              technologies : Array(String) = [] of String)
    normalize_oas_path(raw_url, declared_path_params, technologies)
  end

  def test_extract_unmapped_path_parameters(parameters : Array(Hash(String, JSON::Any)), template_names : Array(String))
    extract_unmapped_path_parameters(parameters, template_names)
  end

  def test_path_template_names(path : String)
    path_template_names(path)
  end

  def test_operation_methods(method : String)
    operation_methods(method)
  end

  def test_swagger_url_parts(raw_url : String)
    swagger_url_parts(raw_url)
  end

  def test_document_server_url(raw_url : String)
    document_server_url(raw_url)
  end

  def test_path_template_shape(path : String)
    path_template_shape(path)
  end

  def test_path_template_renames(from : String, to : String)
    path_template_renames(from, to)
  end
end

describe OutputBuilderOasCommon do
  helper = OasCommonTestHelper.new

  {% for builder_type in [OutputBuilderOas2, OutputBuilderOas3] %}
    it "omits logging-only reads from {{ builder_type.id }} and keeps independently used inputs" do
      observed = Param.new("trace", "", "query")
      observed.add_tag(Tag.new("logging-only", "Read by a logging dependency", "python_fastapi"))
      unrelated = Param.new("keep", "", "header")
      unrelated.add_tag(Tag.new("logging-only", "Custom tag", "other"))
      endpoint = Endpoint.new("/log", "GET", [observed, unrelated])
      other = Endpoint.new("/both", "GET", [observed])
      other.push_param(Param.new("trace", "", "query"))
      other.params.first.logging_only?.should be_false
      endpoint.params.first.logging_only?.should be_true

      builder = {{ builder_type }}.new(create_test_options)
      builder.io = IO::Memory.new
      builder.print([endpoint, other])
      paths = JSON.parse(builder.io.to_s)["paths"]
      paths["/log"]["get"]["parameters"].as_a.map(&.["name"].as_s).should eq(["keep"])
      paths["/both"]["get"]["parameters"].as_a.map(&.["name"].as_s).should eq(["trace"])
      endpoint.params.size.should eq(2)
    end

    it "preserves numeric and boolean parameter enums when {{ builder_type.id }} merges operations" do
      endpoints = [1_i64, 2_i64].map do |version|
        endpoint = Endpoint.new("/versions", "GET")
        version_param = Param.new("version", "", "query")
        version_param.schema = ParamSchema.new("integer", enum_values: [version] of ParamSchema::Scalar)
        endpoint.push_param(version_param)
        preview_param = Param.new("preview", "", "query")
        preview_param.schema = ParamSchema.new("boolean", enum_values: [version == 2] of ParamSchema::Scalar)
        endpoint.push_param(preview_param)
        endpoint
      end

      builder = {{ builder_type }}.new(create_test_options)
      builder.io = IO::Memory.new
      builder.print(endpoints)

      parameters = JSON.parse(builder.io.to_s)["paths"]["/versions"]["get"]["parameters"].as_a
      schemas = parameters.to_h { |parameter| {parameter["name"].as_s, parameter["schema"]? || parameter} }
      schemas["version"]["type"].as_s.should eq("integer")
      schemas["version"]["enum"].as_a.map(&.as_i64).should eq([1_i64, 2_i64])
      schemas["preview"]["type"].as_s.should eq("boolean")
      schemas["preview"]["enum"].as_a.map(&.as_bool).should eq([false, true])
    end

    it "keeps only shared required fields when {{ builder_type.id }} merges request bodies" do
      endpoints = [
        {"/items", [%w[title], %w[quantity]]},
        {"/orders", [%w[id title], %w[id quantity]]},
      ].flat_map do |path, variants|
        variants.map do |names|
          endpoint = Endpoint.new(path, "POST")
          names.each do |name|
            param = Param.new(name, "", "json")
            param.required = true
            endpoint.push_param(param)
          end
          endpoint
        end
      end

      builder = {{ builder_type }}.new(create_test_options)
      builder.io = IO::Memory.new
      builder.print(endpoints)

      paths = JSON.parse(builder.io.to_s)["paths"]
      schemas = ["/items", "/orders"].map do |path|
        operation = paths[path]["post"]
        if request_body = operation["requestBody"]?
          request_body["content"]["application/json"]["schema"]
        else
          operation["parameters"].as_a.find! { |parameter| parameter["in"].as_s == "body" }["schema"]
        end
      end
      schemas[0]["properties"].as_h.keys.sort.should eq(%w[quantity title])
      schemas[0]["required"]?.should be_nil
      schemas[1]["properties"].as_h.keys.sort.should eq(%w[id quantity title])
      schemas[1]["required"].as_a.map(&.as_s).should eq(["id"])
    end
  {% end %}

  describe "#normalize_oas_path" do
    it "normalizes express style optional segments and param syntax" do
      helper.test_normalize_oas_path("/users/:id").should eq("/users/{id}")
      helper.test_normalize_oas_path("/users/[id]", [] of String, ["cfml_wheels"]).should eq("/users/{id}")
      helper.test_normalize_oas_path("/users/<int:id>", [] of String, ["python_django"]).should eq("/users/{id}")
      helper.test_normalize_oas_path("/users/*id", [] of String, ["perl_mojolicious"]).should eq("/users/{id}")
      helper.test_normalize_oas_path("/files/*", [] of String, ["elixir_phoenix"]).should eq("/files/{wildcard}")
    end

    it "keeps hyphens inside colon and bracket path placeholders" do
      # Compojure / Pedestal spell kebab-case params (`:item-id`). `\w+` used to
      # stop at the hyphen and emit `/items/{item}-id` with `item-id` unmapped.
      helper.test_normalize_oas_path("/items/:item-id").should eq("/items/{item-id}")
      helper.test_normalize_oas_path("/api/orders/:order-id").should eq("/api/orders/{order-id}")
      helper.test_normalize_oas_path("/users/[user-id]", [] of String, ["cfml_wheels"]).should eq("/users/{user-id}")
      # A trailing `.ext` stays literal — Express `:id.json` is `{id}.json`.
      helper.test_normalize_oas_path("/docs/:slug.json").should eq("/docs/{slug}.json")
    end

    it "ends a colon placeholder at a hyphen that no word follows" do
      # Express `/flights/:from-:to` used to emit `{from-}{to}`, an undeclared
      # `from-` variable and an unmapped `from`.
      helper.test_normalize_oas_path("/flights/:from-:to", ["from", "to"]).should eq("/flights/{from}-{to}")
      helper.test_normalize_oas_path("/a/:x.:y", ["x", "y"]).should eq("/a/{x}.{y}")
    end

    it "keeps AIP custom verbs that are not declared path params" do
      helper.test_normalize_oas_path("/v1/things/{id}:cancel", ["id"]).should eq("/v1/things/{id}:cancel")
      helper.test_normalize_oas_path("/v1/things:batchGet").should eq("/v1/things:batchGet")
      # A glued placeholder the endpoint does declare still converts.
      helper.test_normalize_oas_path("/user:id", ["id"]).should eq("/user{id}")
    end

    it "names each bare wildcard distinctly" do
      # A path template variable may not repeat, so `/api/*/v1/*` cannot emit
      # `{wildcard}` twice.
      helper.test_normalize_oas_path("/api/*/v1/*", [] of String, ["elixir_phoenix"])
        .should eq("/api/{wildcard}/v1/{wildcard2}")
    end

    it "resolves name-first typed placeholders" do
      # Sanic / Bottle / Marten spell the placeholder `<name:type>`, the
      # reverse of Django / Flask's `<type:name>`.
      helper.test_normalize_oas_path("/users/<id:int>", [] of String, ["python_sanic"]).should eq("/users/{id}")
      helper.test_normalize_oas_path("/posts/<post_id:uuid>", [] of String, ["python_sanic"]).should eq("/posts/{post_id}")
      helper.test_normalize_oas_path("/n/<int(min=1):page>", [] of String, ["python_flask"]).should eq("/n/{page}")
    end

    it "prefers the endpoint's declared path params for typed placeholders" do
      helper.test_normalize_oas_path("/a/<foo:bar>", ["bar"], ["python_django"]).should eq("/a/{bar}")
      helper.test_normalize_oas_path("/a/<foo:bar>", ["foo"], ["crystal_marten"]).should eq("/a/{foo}")
    end

    it "collapses resource patterns and constrained placeholders" do
      # Google AIP / gRPC transcoding — the pattern is a constraint on `name`,
      # and left in place the `*` pass nested braces inside the placeholder.
      helper.test_normalize_oas_path("/v1/{name=projects/*/locations/*}/res")
        .should eq("/v1/{name}/res")
      # Play routes spell a constrained param `$path<.+>`.
      helper.test_normalize_oas_path("/files/$path<.+>").should eq("/files/{path}")
    end

    it "collapses catch-all placeholders that keep the star inside the braces" do
      # Armeria writes the rest-of-path capture as `{*filePath}`, Salvo as
      # `{**path}`, ASP.NET and Spring as `{*slug}`. The `*` passes used to run
      # inside the existing placeholder and emit the nested, unbalanced
      # `{{filePath}}` / `{{wildcard}{path}}` — not path templates at all, and
      # their declared `filePath` / `path` parameters bound to nothing.
      helper.test_normalize_oas_path("/annotated/files/{*filePath}")
        .should eq("/annotated/files/{filePath}")
      helper.test_normalize_oas_path("/assets/{**path}").should eq("/assets/{path}")
      # A bare `*` segment still becomes a named variable.
      helper.test_normalize_oas_path("/files/*", [] of String, ["elixir_phoenix"]).should eq("/files/{wildcard}")
    end

    it "keeps literal stars and brackets for frameworks that do not use them as params" do
      helper.test_normalize_oas_path("/star*", [] of String, ["js_express"]).should eq("/star*")
      helper.test_normalize_oas_path("/[abc]", [] of String, ["js_express"]).should eq("/[abc]")
      helper.test_normalize_oas_path("/files/*").should eq("/files/*")
    end

    it "keeps literal angle brackets unless the framework uses them as params" do
      helper.test_normalize_oas_path("/files/<id>", [] of String, ["js_express"]).should eq("/files/<id>")
      helper.test_normalize_oas_path("/users/<script>alert(1)</script>", [] of String, ["js_express"])
        .should eq("/users/<script>alert(1)</script>")
      helper.test_normalize_oas_path("/files/<id>", [] of String, ["python_flask"]).should eq("/files/{id}")
      # No technology: still a placeholder. Callers build endpoints before a
      # framework is known (`/users/<int:user_id>` in the OAS specs).
      helper.test_normalize_oas_path("/users/<int:user_id>").should eq("/users/{user_id}")
    end
  end

  describe "#extract_unmapped_path_parameters" do
    it "drops path parameters with no matching template expression" do
      parameters = [
        {"name" => JSON::Any.new("id"), "in" => JSON::Any.new("path")},
        {"name" => JSON::Any.new("q"), "in" => JSON::Any.new("query")},
        {"name" => JSON::Any.new("ghost"), "in" => JSON::Any.new("path")},
      ]

      helper.test_extract_unmapped_path_parameters(parameters, ["id"]).should eq(["ghost"])
      parameters.map(&.["name"].as_s).should eq(["id", "q"])
    end
  end

  describe "#path_template_names" do
    it "extracts path template parameter names" do
      helper.test_path_template_names("/users/{id}/posts/{post_id}").should eq(["id", "post_id"])
    end
  end

  describe "#operation_methods" do
    it "returns valid operation methods" do
      helper.test_operation_methods("GET").should eq(["get"])
      helper.test_operation_methods("POST").should eq(["post"])
    end

    it "expands ANY/ALL methods into all valid HTTP methods" do
      methods = helper.test_operation_methods("ANY")
      methods.should contain("get")
      methods.should contain("post")
      methods.should contain("delete")
    end

    it "returns empty array for unrecognized methods" do
      helper.test_operation_methods("INVALID").should be_empty
      helper.test_operation_methods("FORWARD").should be_empty
      helper.test_operation_methods("USE").should be_empty
    end
  end

  describe "#swagger_url_parts" do
    it "parses url parts properly" do
      parts = helper.test_swagger_url_parts("https://api.example.com/v1")
      parts[:host].should eq("api.example.com")
      parts[:schemes].should eq(["https"])
    end

    it "handles scheme-less urls" do
      parts = helper.test_swagger_url_parts("api.example.com/v1")
      parts[:host].should eq("api.example.com")
      parts[:schemes].should eq(["http", "https"])
    end

    it "keeps an explicit port in the Swagger host" do
      # Swagger 2.0's `host` is `host[:port]`; dropping the port aimed every
      # generated client at 443/80 instead of the port `-u` named.
      helper.test_swagger_url_parts("https://api.example.com:8443/v2")[:host]
        .should eq("api.example.com:8443")
      helper.test_swagger_url_parts("api.example.com:8080")[:host]
        .should eq("api.example.com:8080")
    end

    it "leaves a default port off the Swagger host" do
      helper.test_swagger_url_parts("https://api.example.com/")[:host]
        .should eq("api.example.com")
      helper.test_swagger_url_parts("https://api.example.com:443/v2")[:host]
        .should eq("api.example.com")
      helper.test_swagger_url_parts("http://api.example.com:80/v2")[:host]
        .should eq("api.example.com")
    end

    it "reports no host when the url names none" do
      helper.test_swagger_url_parts("")[:host].should be_nil
      helper.test_swagger_url_parts("")[:schemes].should eq(["http", "https"])
    end
  end

  describe "#document_server_url" do
    it "drops the base path the optimizer already prefixed onto every route" do
      helper.test_document_server_url("https://api.example.com/v2")
        .should eq("https://api.example.com")
      helper.test_document_server_url("https://api.example.com:8443/v2")
        .should eq("https://api.example.com:8443")
      helper.test_document_server_url("https://api.example.com")
        .should eq("https://api.example.com")
      helper.test_document_server_url("").should eq("http://localhost")
    end

    it "falls back to a bare root when the url names no authority" do
      helper.test_document_server_url("/api").should eq("/")
    end
  end

  describe "#path_template_shape" do
    it "erases template variable names" do
      # OAS 2.0 and 3.x both treat two templated paths with the same
      # hierarchy but different variable names as one path.
      helper.test_path_template_shape("/users/{id}").should eq("/users/{}")
      helper.test_path_template_shape("/users/{userId}").should eq("/users/{}")
      helper.test_path_template_shape("/users/{id}/posts/{postId}")
        .should eq("/users/{}/posts/{}")
      helper.test_path_template_shape("/users/id").should eq("/users/id")
    end
  end

  describe "#path_template_renames" do
    it "maps variable names slot by slot" do
      helper.test_path_template_renames("/users/{userId}", "/users/{id}")
        .should eq({"userId" => "id"})
      helper.test_path_template_renames("/a/{x}/b/{y}", "/a/{p}/b/{q}")
        .should eq({"x" => "p", "y" => "q"})
    end

    it "reports nothing for names that already agree" do
      helper.test_path_template_renames("/a/{x}/b/{y}", "/a/{x}/b/{q}")
        .should eq({"y" => "q"})
    end
  end
end
