require "../../engines/specification_engine"
require "../../engines/openapi_contract"
require "../../../utils/yaml"
require "uri"

module Analyzer::Specification
  class Oas3 < SpecificationEngine
    analyzer_for "oas3"

    include OpenAPIContract

    HTTP_METHODS = {"get", "post", "put", "delete", "patch", "options", "head", "trace"}

    # Polymorphic request schemas are shared by many operations. Build each
    # document's direct allOf parent index once rather than rescanning every
    # component for each request body.
    @json_discriminator_index_by_doc = {} of String => Hash(String, Array(String))
    @yaml_discriminator_index_by_doc = {} of String => Hash(String, Array(String))

    private def supports_oas32?(version : String?) : Bool
      !!version.try { |value| value == "3.2" || value.starts_with?("3.2.") }
    end

    # A server entry that is not a mapping (`servers: ["bad", {url: /api}]`)
    # contributes nothing; it must not cost the entries after it.
    def get_base_path(servers : JSON::Any)
      server_base_path(servers.as_a.compact_map { |server_obj| server_url_json(server_obj) if server_obj.as_h? })
    end

    def get_base_path(servers : YAML::Any)
      server_base_path(servers.as_a.compact_map { |server_obj| server_url_yaml(server_obj) if server_obj.as_h? })
    end

    # Maps an OAS3 request-body content type to a Noir param type.
    private def param_type_for_content(content_type : String) : String?
      media_type = content_type.split(';', 2).first.strip.downcase
      case media_type
      when "application/json"
        "json"
      when "application/x-www-form-urlencoded"
        "form"
      when .starts_with?("multipart/form-data")
        "form"
      else
        if media_type.ends_with?("+json")
          "json"
        end
      end
    end

    # Walks an OAS3 schema, emitting one Param per top-level property.
    # Follows `$ref` and flattens `allOf` so referenced/composed schemas
    # surface their members.
    private def collect_schema_props_json(doc : SpecDoc(JSON::Any), schema : JSON::Any, param_type : String, params : Array(Param), seen : Set(String) = Set(String).new, schema_ref : String? = nil)
      # JSON Schema allows boolean `items` etc.; a scalar node makes the
      # `["..."]?` subscripts below raise "Expected Hash".
      return unless schema.as_h?
      if ref = schema["$ref"]?.try(&.as_s?)
        follow_schema_ref_json(doc, ref, param_type, params, seen)
        return
      end

      if items = schema["items"]?
        collect_schema_props_json(doc, items, param_type, params, seen)
      end

      if props = schema["properties"]?.try(&.as_h?)
        required_names = Set(String).new
        if entries = schema["required"]?.try(&.as_a?)
          entries.each { |entry| required_names << name if name = entry.as_s? }
        end
        props.each do |name, prop|
          next if read_only_property?(prop)
          add_param(params, name.to_s, param_type, schema: request_schema(doc, prop, param_type),
            required: required_names.includes?(name.to_s))
        end
      end

      if all_of = schema["allOf"]?.try(&.as_a?)
        all_of.each { |s| collect_schema_props_json(doc, s, param_type, params, seen) }
      end

      if one_of = schema["oneOf"]?.try(&.as_a?)
        one_of.each { |s| collect_schema_props_json(doc, s, param_type, params, seen) }
      end

      if any_of = schema["anyOf"]?.try(&.as_a?)
        any_of.each { |s| collect_schema_props_json(doc, s, param_type, params, seen) }
      end

      collect_discriminator_subtypes_json(doc, schema, param_type, params, seen, schema_ref)
    end

    private def collect_schema_props_yaml(doc : SpecDoc(YAML::Any), schema : YAML::Any, param_type : String, params : Array(Param), seen : Set(String) = Set(String).new, schema_ref : String? = nil)
      # JSON Schema allows boolean `items` etc.; a scalar node makes the
      # `[...]?` subscripts below raise "Expected Hash".
      return unless schema.as_h?
      if ref_node = schema[YAML::Any.new("$ref")]?
        if ref = ref_node.as_s?
          follow_schema_ref_yaml(doc, ref, param_type, params, seen)
        end
        return
      end

      if items_node = schema[YAML::Any.new("items")]?
        collect_schema_props_yaml(doc, items_node, param_type, params, seen)
      end

      if props_node = schema[YAML::Any.new("properties")]?
        if props = props_node.as_h?
          required_names = Set(String).new
          if entries_node = schema[YAML::Any.new("required")]?
            if entries = entries_node.as_a?
              entries.each { |entry| required_names << name if name = entry.as_s? }
            end
          end
          props.each do |name, prop|
            next if read_only_property?(prop)
            add_param(params, name.to_s, param_type, schema: request_schema(doc, prop, param_type),
              required: required_names.includes?(name.to_s))
          end
        end
      end

      if all_of_node = schema[YAML::Any.new("allOf")]?
        if all_of = all_of_node.as_a?
          all_of.each { |s| collect_schema_props_yaml(doc, s, param_type, params, seen) }
        end
      end

      if one_of_node = schema[YAML::Any.new("oneOf")]?
        if one_of = one_of_node.as_a?
          one_of.each { |s| collect_schema_props_yaml(doc, s, param_type, params, seen) }
        end
      end

      if any_of_node = schema[YAML::Any.new("anyOf")]?
        if any_of = any_of_node.as_a?
          any_of.each { |s| collect_schema_props_yaml(doc, s, param_type, params, seen) }
        end
      end

      collect_discriminator_subtypes_yaml(doc, schema, param_type, params, seen, schema_ref)
    end

    # `seen` is the same set `$ref` walks already use. A mapping target that
    # `allOf`s back to this schema, or a mapping that names a schema the
    # implicit scan would also find, stops on the second visit.
    private def follow_schema_ref_json(doc : SpecDoc(JSON::Any), ref : String, param_type : String, params : Array(Param), seen : Set(String)) : Nil
      return unless seen.add?(ref_key(doc, ref))
      return unless resolved = resolve_ref_json(doc, ref)
      node, ref_doc = resolved
      collect_schema_props_json(ref_doc, node, param_type, params, seen, ref)
    end

    private def follow_schema_ref_yaml(doc : SpecDoc(YAML::Any), ref : String, param_type : String, params : Array(Param), seen : Set(String)) : Nil
      return unless seen.add?(ref_key(doc, ref))
      return unless resolved = resolve_ref_yaml(doc, ref)
      node, ref_doc = resolved
      collect_schema_props_yaml(ref_doc, node, param_type, params, seen, ref)
    end

    private def collect_discriminator_subtypes_json(doc : SpecDoc(JSON::Any), schema : JSON::Any, param_type : String, params : Array(Param), seen : Set(String), schema_ref : String?) : Nil
      return unless disc = schema["discriminator"]?.try(&.as_h?)
      mapped = [] of String
      if mapping = disc["mapping"]?.try(&.as_h?)
        mapping.each_value do |target|
          next unless ref = target.as_s?
          mapped << ref
          follow_schema_ref_json(doc, ref, param_type, params, seen)
        end
      end
      return unless base = schema_ref
      implicit_subtype_refs_json(doc, base, mapped).each do |ref|
        follow_schema_ref_json(doc, ref, param_type, params, seen)
      end
    end

    private def collect_discriminator_subtypes_yaml(doc : SpecDoc(YAML::Any), schema : YAML::Any, param_type : String, params : Array(Param), seen : Set(String), schema_ref : String?) : Nil
      return unless disc = schema[YAML::Any.new("discriminator")]?.try(&.as_h?)
      mapped = [] of String
      if mapping = disc[YAML::Any.new("mapping")]?.try(&.as_h?)
        mapping.each_value do |target|
          next unless ref = target.as_s?
          mapped << ref
          follow_schema_ref_yaml(doc, ref, param_type, params, seen)
        end
      end
      return unless base = schema_ref
      implicit_subtype_refs_yaml(doc, base, mapped).each do |ref|
        follow_schema_ref_yaml(doc, ref, param_type, params, seen)
      end
    end

    private def implicit_subtype_refs_json(doc : SpecDoc(JSON::Any), base_ref : String, mapped : Array(String)) : Array(String)
      refs = [] of String
      return refs if schema_ref_pointer(base_ref).empty?
      mapped_keys = mapped.map { |ref| schema_ref_key(doc, ref) }.to_set
      subtypes = json_discriminator_index(doc)[schema_ref_key(doc, base_ref)]?
      return refs unless subtypes
      subtypes.each do |ref|
        next if mapped_keys.includes?(schema_ref_key(doc, ref))
        refs << ref
      end
      refs
    end

    private def json_discriminator_index(doc : SpecDoc(JSON::Any)) : Hash(String, Array(String))
      key = File.expand_path(doc.path)
      return @json_discriminator_index_by_doc[key] if @json_discriminator_index_by_doc.has_key?(key)

      index = {} of String => Array(String)
      schemas = doc.root["components"]?.try(&.["schemas"]?).try(&.as_h?)
      if schemas
        schemas.each do |name, schema|
          next unless schema.as_h?
          child_ref = "#/components/schemas/#{schema_ref_name(name.to_s)}"
          next unless parts = schema["allOf"]?.try(&.as_a?)
          parts.each do |part|
            next unless part.as_h?
            parent_ref = part["$ref"]?.try(&.as_s?)
            next unless parent_ref
            children = index[schema_ref_key(doc, parent_ref)] ||= [] of String
            children << child_ref unless children.includes?(child_ref)
          end
        end
      end

      @json_discriminator_index_by_doc[key] = index
    end

    private def implicit_subtype_refs_yaml(doc : SpecDoc(YAML::Any), base_ref : String, mapped : Array(String)) : Array(String)
      refs = [] of String
      return refs if schema_ref_pointer(base_ref).empty?
      mapped_keys = mapped.map { |ref| schema_ref_key(doc, ref) }.to_set
      subtypes = yaml_discriminator_index(doc)[schema_ref_key(doc, base_ref)]?
      return refs unless subtypes
      subtypes.each do |ref|
        next if mapped_keys.includes?(schema_ref_key(doc, ref))
        refs << ref
      end
      refs
    end

    private def yaml_discriminator_index(doc : SpecDoc(YAML::Any)) : Hash(String, Array(String))
      key = File.expand_path(doc.path)
      return @yaml_discriminator_index_by_doc[key] if @yaml_discriminator_index_by_doc.has_key?(key)

      index = {} of String => Array(String)
      schemas = doc.root[YAML::Any.new("components")]?.try(&.[YAML::Any.new("schemas")]?).try(&.as_h?)
      if schemas
        schemas.each do |name, schema|
          next unless schema.as_h?
          child_ref = "#/components/schemas/#{schema_ref_name(name.to_s)}"
          next unless parts = schema[YAML::Any.new("allOf")]?.try(&.as_a?)
          parts.each do |part|
            parent_ref = part.as_h?.try(&.[YAML::Any.new("$ref")]?).try(&.as_s?)
            next unless parent_ref
            children = index[schema_ref_key(doc, parent_ref)] ||= [] of String
            children << child_ref unless children.includes?(child_ref)
          end
        end
      end

      @yaml_discriminator_index_by_doc[key] = index
    end

    # Preserve the source document when comparing discriminator refs: two
    # files may both define `#/components/schemas/Base` independently.
    private def schema_ref_key(doc : SpecDoc, ref : String) : String
      file, pointer = split_ref(ref)
      source = if file.empty?
                 File.expand_path(doc.path)
               elsif file.matches?(REMOTE_REF)
                 file
               else
                 File.expand_path(file, File.dirname(doc.path))
               end
      "#{source}\u0000#{pointer}"
    end

    private def schema_ref_name(name : String) : String
      name.gsub("~", "~0").gsub("/", "~1")
    end

    private def schema_ref_pointer(ref : String) : String
      split_ref(ref)[1]
    end

    # Standard Path Item operations, plus OAS 3.2 `additionalOperations`, of
    # a JSON or YAML path item.
    private def each_path_operation(path_item : Hash, oas32 : Bool, &)
      path_item.each do |method, method_obj|
        key = method.to_s
        if key.downcase == "additionaloperations"
          next unless oas32
          next unless ops = method_obj.as_h?
          ops.each do |name, op|
            yield name.to_s, op
          end
        elsif HTTP_METHODS.includes?(key.downcase) || (oas32 && key.downcase == "query")
          yield key, method_obj
        end
      end
    end

    # A Parameter Object uses either `schema` or a single-entry `content`
    # map. Keep the schema metadata in both forms so parameter payloads stay
    # available to downstream consumers.
    private def parameter_schema_json(doc : SpecDoc(JSON::Any), param_obj : JSON::Any, location : String) : ParamSchema?
      if schema = param_obj["schema"]?
        return request_schema(doc, schema, location)
      end
      return unless content = param_obj["content"]?.try(&.as_h?)
      content.each_value do |media_obj|
        next unless media = media_obj.as_h?
        if schema = media["schema"]?
          return request_schema(doc, schema, location)
        end
      end
      nil
    end

    private def parameter_schema_yaml(doc : SpecDoc(YAML::Any), param_obj : YAML::Any, location : String) : ParamSchema?
      if schema = param_obj[YAML::Any.new("schema")]?
        return request_schema(doc, schema, location)
      end
      return unless content = param_obj[YAML::Any.new("content")]?.try(&.as_h?)
      content.each_value do |media_obj|
        next unless media = media_obj.as_h?
        if schema = media[YAML::Any.new("schema")]?
          return request_schema(doc, schema, location)
        end
      end
      nil
    end

    # `seen` is not optional bookkeeping here: a parameter may be a `$ref` to
    # a parameter that is itself a `$ref`, and two documents that name each
    # other would otherwise recurse until the stack ran out.
    private def extract_param_json(doc : SpecDoc(JSON::Any), param_obj : JSON::Any, params : Array(Param), seen : Set(String) = Set(String).new)
      # A `null` or scalar entry in a `parameters` list costs only itself.
      return unless param_obj.as_h?
      if ref = param_obj["$ref"]?.try(&.as_s?)
        return unless seen.add?(ref_key(doc, ref))
        if resolved = resolve_ref_json(doc, ref)
          node, ref_doc = resolved
          extract_param_json(ref_doc, node, params, seen)
        end
        return
      end

      name = param_obj["name"]?.try(&.as_s?) || ""
      location = param_obj["in"]?.try(&.as_s?) || ""
      return if name.empty?
      case location
      when "path"
        if @request_contract
          add_param(params, name, "path", schema: parameter_schema_json(doc, param_obj, "path"), required: true)
        end
      when "query"
        add_param(params, name, "query", schema: parameter_schema_json(doc, param_obj, "query"), required: param_obj["required"]?.try(&.as_bool?) || false)
      when "header"
        add_param(params, name, "header", schema: parameter_schema_json(doc, param_obj, "header"), required: param_obj["required"]?.try(&.as_bool?) || false)
      when "cookie"
        add_param(params, name, "cookie", schema: parameter_schema_json(doc, param_obj, "cookie"), required: param_obj["required"]?.try(&.as_bool?) || false)
      end
    end

    private def extract_param_yaml(doc : SpecDoc(YAML::Any), param_obj : YAML::Any, params : Array(Param), seen : Set(String) = Set(String).new)
      return unless param_obj.as_h?
      if ref_node = param_obj[YAML::Any.new("$ref")]?
        if ref = ref_node.as_s?
          return unless seen.add?(ref_key(doc, ref))
          if resolved = resolve_ref_yaml(doc, ref)
            node, ref_doc = resolved
            extract_param_yaml(ref_doc, node, params, seen)
          end
        end
        return
      end

      name = param_obj[YAML::Any.new("name")]?.try(&.as_s?) || ""
      location = param_obj[YAML::Any.new("in")]?.try(&.as_s?) || ""
      return if name.empty?
      case location
      when "path"
        if @request_contract
          add_param(params, name, "path", schema: parameter_schema_yaml(doc, param_obj, "path"), required: true)
        end
      when "query"
        add_param(params, name, "query", schema: parameter_schema_yaml(doc, param_obj, "query"), required: param_obj["required"]?.try(&.as_bool?) || false)
      when "header"
        add_param(params, name, "header", schema: parameter_schema_yaml(doc, param_obj, "header"), required: param_obj["required"]?.try(&.as_bool?) || false)
      when "cookie"
        add_param(params, name, "cookie", schema: parameter_schema_yaml(doc, param_obj, "cookie"), required: param_obj["required"]?.try(&.as_bool?) || false)
      end
    end

    # Builds `scheme name => Param` from `components.securitySchemes`. An
    # `apiKey` scheme is a concrete request parameter (header/query/cookie);
    # token schemes (`http` bearer/basic, `oauth2`, `openIdConnect`) ride on the
    # `Authorization` header. This mirrors how the Insomnia analyzer turns auth
    # config into params, so a documented requirement isn't a false negative.
    private def security_schemes_json(doc : SpecDoc(JSON::Any)) : Hash(String, Param)
      result = {} of String => Param
      return result unless components = doc.root["components"]?.try(&.as_h?)
      return result unless schemes = components["securitySchemes"]?.try(&.as_h?)
      schemes.each do |name, obj|
        if param = security_scheme_param_json(doc, obj)
          result[name.to_s] = param
        end
      end
      result
    end

    private def security_scheme_param_json(doc : SpecDoc(JSON::Any), obj : JSON::Any, seen : Set(String) = Set(String).new) : Param?
      return unless obj_h = obj.as_h?
      if ref = obj_h["$ref"]?.try(&.as_s?)
        return unless seen.add?(ref_key(doc, ref))
        if resolved = resolve_ref_json(doc, ref)
          node, ref_doc = resolved
          return security_scheme_param_json(ref_doc, node, seen)
        end
        return
      end

      case obj_h["type"]?.try(&.as_s?).try(&.downcase)
      when "apikey"
        name = obj_h["name"]?.try(&.as_s?) || ""
        return if name.empty?
        case obj_h["in"]?.try(&.as_s?)
        when "header" then Param.new(name, "", "header")
        when "query"  then Param.new(name, "", "query")
        when "cookie" then Param.new(name, "", "cookie")
        end
      when "http", "oauth2", "openidconnect"
        Param.new("Authorization", "", "header")
      end
    end

    private def security_schemes_yaml(doc : SpecDoc(YAML::Any)) : Hash(String, Param)
      result = {} of String => Param
      return result unless components = doc.root[YAML::Any.new("components")]?.try(&.as_h?)
      return result unless schemes = components[YAML::Any.new("securitySchemes")]?.try(&.as_h?)
      schemes.each do |name, obj|
        if param = security_scheme_param_yaml(doc, obj)
          result[name.to_s] = param
        end
      end
      result
    end

    private def security_scheme_param_yaml(doc : SpecDoc(YAML::Any), obj : YAML::Any, seen : Set(String) = Set(String).new) : Param?
      return unless obj_h = obj.as_h?
      if ref_node = obj_h[YAML::Any.new("$ref")]?
        if ref = ref_node.as_s?
          return unless seen.add?(ref_key(doc, ref))
          if resolved = resolve_ref_yaml(doc, ref)
            node, ref_doc = resolved
            return security_scheme_param_yaml(ref_doc, node, seen)
          end
        end
        return
      end

      case obj_h[YAML::Any.new("type")]?.try(&.as_s?).try(&.downcase)
      when "apikey"
        name = obj_h[YAML::Any.new("name")]?.try(&.as_s?) || ""
        return if name.empty?
        case obj_h[YAML::Any.new("in")]?.try(&.as_s?)
        when "header" then Param.new(name, "", "header")
        when "query"  then Param.new(name, "", "query")
        when "cookie" then Param.new(name, "", "cookie")
        end
      when "http", "oauth2", "openidconnect"
        Param.new("Authorization", "", "header")
      end
    end

    private def extract_request_body_json(doc : SpecDoc(JSON::Any), request_body : JSON::Any, params : Array(Param), seen : Set(String) = Set(String).new)
      return unless request_body.as_h?
      # The requestBody object itself can be $ref'd to components.requestBodies.
      if ref = request_body["$ref"]?.try(&.as_s?)
        return unless seen.add?(ref_key(doc, ref))
        if resolved = resolve_ref_json(doc, ref)
          node, ref_doc = resolved
          extract_request_body_json(ref_doc, node, params, seen)
        end
        return
      end
      return unless content = request_body["content"]?.try(&.as_h?)
      content.each do |content_type, content_obj|
        next unless param_type = param_type_for_content(content_type.to_s)
        # `application/json:` left empty declares the media type, no schema.
        next unless content_obj.as_h?
        if schema = content_obj["schema"]?
          collect_schema_props_json(doc, schema, param_type, params)
        end
      end
    end

    private def extract_request_body_yaml(doc : SpecDoc(YAML::Any), request_body : YAML::Any, params : Array(Param), seen : Set(String) = Set(String).new)
      return unless request_body.as_h?
      if ref_node = request_body[YAML::Any.new("$ref")]?
        if ref = ref_node.as_s?
          return unless seen.add?(ref_key(doc, ref))
          if resolved = resolve_ref_yaml(doc, ref)
            node, ref_doc = resolved
            extract_request_body_yaml(ref_doc, node, params, seen)
          end
        end
        return
      end
      return unless content_node = request_body[YAML::Any.new("content")]?
      return unless content = content_node.as_h?
      content.each do |content_type, content_obj|
        next unless param_type = param_type_for_content(content_type.to_s)
        # `application/json:` left empty declares the media type, no schema.
        next unless content_obj.as_h?
        if schema_node = content_obj[YAML::Any.new("schema")]?
          collect_schema_props_yaml(doc, schema_node, param_type, params)
        end
      end
    end

    def analyze
      each_spec_file(Noir::LocatorKeys::OAS3_JSON) do |path|
        content = read_file_content(path)
        process_document(path, content, parse_json_lenient(content))
      end
      each_spec_file(Noir::LocatorKeys::OAS3_YAML) do |path|
        content = read_file_content(path)
        process_document(path, content, parse_spec_yaml(content))
      end
      @result
    end

    private def process_document(path, content, root : JSON::Any)
      process_paths_json(SpecDoc.new(root, path), document_base(root, path), Details.new(PathInfo.new(path)),
        Noir::SpecLineIndex.json(content, "paths"))
    end

    private def process_document(path, content, root : YAML::Any)
      process_paths_yaml(SpecDoc.new(root, path), document_base(root, path), Details.new(PathInfo.new(path)),
        Noir::SpecLineIndex.yaml(content, "paths"))
    end

    private def document_base(root, path)
      get_base_path(root["servers"])
    rescue e
      @logger.debug "Exception of #{path}/servers"
      @logger.debug_sub e
      @url
    end

    # OpenAPI 3.1+ permits a document containing only components or webhooks.
    private def optional_paths_absent?(root)
      !root["paths"]? && !root["openapi"].to_s.starts_with?("3.0.") &&
        (root["components"]?.try(&.as_h?) || root["webhooks"]?.try(&.as_h?))
    end

    private def process_paths_json(doc : SpecDoc(JSON::Any), base_path : String, details : Details,
                                   line_index : Noir::SpecLineIndex)
      schemes = security_schemes_json(doc)
      defined_schemes = defined_security_schemes(doc.root["components"]?.try(&.as_h?).try(&.["securitySchemes"]?))
      global_security = doc.root["security"]?
      oas32 = supports_oas32?(doc.root["openapi"]?.try(&.as_s?))
      return if optional_paths_absent?(doc.root)
      paths = openapi_paths(doc)
      paths.each do |path, path_obj|
        # Extensions are legal members of the Paths Object, but do not
        # describe request paths even if their value resembles an operation.
        next unless path.starts_with?('/')
        path_item, item_doc = resolve_path_item_json(doc, path_obj)
        # A Path Item that did not resolve to a mapping — a ref to a scalar,
        # a `null` entry — costs itself and nothing else. Calling `as_h` on
        # it below would raise past the loop and take every path after it,
        # which is precisely how one unreadable ref used to lose a whole
        # document.
        next unless path_item_h = path_item.as_h?

        path_level_params = [] of Param
        if shared = path_item_h["parameters"]?.try(&.as_a?)
          shared.each do |param_obj|
            extract_param_json(item_doc, param_obj, path_level_params)
          end
        end

        path_base = scoped_base_path(path_item_h["servers"]?, base_path)

        each_path_operation(path_item_h, oas32) do |method, method_obj|
          # The operation's own params live in the file a `$ref` names.
          method_obj, op_doc = resolve_path_item_json(item_doc, method_obj)
          params = path_level_params.dup
          effective_security = global_security
          op_base = scoped_base_path(method_obj.as_h?.try(&.["servers"]?), path_base)

          begin
            if method_obj_h = method_obj.as_h?
              if method_params = method_obj_h["parameters"]?.try(&.as_a?)
                operation_params = [] of Param
                method_params.each do |param_obj|
                  extract_param_json(op_doc, param_obj, operation_params)
                end
                override_inherited_params(params, operation_params)
              end

              if request_body = method_obj_h["requestBody"]?
                extract_request_body_json(op_doc, request_body, params)
              end

              effective_security = method_obj_h["security"] if method_obj_h.has_key?("security")
            end
          rescue e
            record_skipped_entry(item_doc.path, "parameters of #{method.to_s.upcase} #{path}", e)
          end

          apply_security(effective_security, schemes, params)

          op_details = operation_details(details, line_index, ["paths", path, method])
          push_operation(join_base_path(op_base, path), method.upcase(:ascii), params, op_details, effective_security,
            !declares_security?(method_obj), defined_schemes)
        rescue e
          record_skipped_entry(doc.path, "#{method.to_s.upcase} #{path}", e)
        end
      rescue e
        # One path item that raised costs itself, not every path after it.
        record_skipped_entry(doc.path, "path item #{path}", e)
      end
    rescue e
      record_skipped_entry(doc.path, "paths", e)
    end

    private def process_paths_yaml(doc : SpecDoc(YAML::Any), base_path : String, details : Details,
                                   line_index : Noir::SpecLineIndex)
      schemes = security_schemes_yaml(doc)
      defined_schemes = defined_security_schemes(doc.root[YAML::Any.new("components")]?.try(&.as_h?).try(&.[YAML::Any.new("securitySchemes")]?))
      global_security = doc.root[YAML::Any.new("security")]?
      oas32 = supports_oas32?(doc.root[YAML::Any.new("openapi")]?.try(&.as_s?))
      return if optional_paths_absent?(doc.root)
      paths = openapi_paths(doc)
      paths.each do |path, path_obj|
        # Extensions are legal members of the Paths Object, but do not
        # describe request paths even if their value resembles an operation.
        next unless path.to_s.starts_with?('/')
        path_item, item_doc = resolve_path_item_yaml(doc, path_obj)
        # See `process_paths_json`: a Path Item that is not a mapping must
        # not take the paths after it down with it.
        next unless path_item_h = path_item.as_h?

        path_level_params = [] of Param
        if shared_node = path_item_h[YAML::Any.new("parameters")]?
          if shared = shared_node.as_a?
            shared.each do |param_obj|
              extract_param_yaml(item_doc, param_obj, path_level_params)
            end
          end
        end

        path_base = scoped_base_path(path_item_h[YAML::Any.new("servers")]?, base_path)

        each_path_operation(path_item_h, oas32) do |method, method_obj|
          # The operation's own params live in the file a `$ref` names.
          method_obj, op_doc = resolve_path_item_yaml(item_doc, method_obj)
          params = path_level_params.dup
          effective_security = global_security
          op_base = scoped_base_path(method_obj.as_h?.try(&.[YAML::Any.new("servers")]?), path_base)

          begin
            if method_obj_h = method_obj.as_h?
              if method_params_node = method_obj_h[YAML::Any.new("parameters")]?
                if method_params = method_params_node.as_a?
                  operation_params = [] of Param
                  method_params.each do |param_obj|
                    extract_param_yaml(op_doc, param_obj, operation_params)
                  end
                  override_inherited_params(params, operation_params)
                end
              end

              if request_body = method_obj_h[YAML::Any.new("requestBody")]?
                extract_request_body_yaml(op_doc, request_body, params)
              end

              effective_security = method_obj_h[YAML::Any.new("security")] if method_obj_h.has_key?(YAML::Any.new("security"))
            end
          rescue e
            record_skipped_entry(item_doc.path, "parameters of #{method.to_s.upcase} #{path}", e)
          end

          apply_security(effective_security, schemes, params)

          op_details = operation_details(details, line_index, ["paths", path.to_s, method.to_s])
          push_operation(join_base_path(op_base, path.to_s), method.upcase(:ascii), params, op_details, effective_security,
            !declares_security?(method_obj), defined_schemes)
        rescue e
          record_skipped_entry(doc.path, "#{method.to_s.upcase} #{path}", e)
        end
      rescue e
        # One path item that raised costs itself, not every path after it.
        record_skipped_entry(doc.path, "path item #{path}", e)
      end
    rescue e
      record_skipped_entry(doc.path, "paths", e)
    end
  end
end
