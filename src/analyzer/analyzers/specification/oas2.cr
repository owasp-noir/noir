require "../../engines/specification_engine"
require "../../engines/openapi_contract"
require "../../../utils/yaml"

module Analyzer::Specification
  class Oas2 < SpecificationEngine
    analyzer_for "oas2"

    include OpenAPIContract

    HTTP_METHODS = {"get", "post", "put", "delete", "patch", "options", "head", "trace"}

    # Walks a body schema and emits a Param per top-level property.
    private def collect_body_props_json(doc : SpecDoc(JSON::Any), schema : JSON::Any, param_type : String, params : Array(Param), seen : Set(String) = Set(String).new)
      # `schema: null`, a boolean `items`: nothing to read, nothing to raise.
      return unless schema.as_h?
      if ref = schema["$ref"]?.try(&.as_s?)
        return unless seen.add?(ref_key(doc, ref))
        if resolved = resolve_ref_json(doc, ref)
          node, ref_doc = resolved
          collect_body_props_json(ref_doc, node, param_type, params, seen)
        end
        return
      end

      if items = schema["items"]?
        collect_body_props_json(doc, items, param_type, params, seen)
      end

      if props = schema["properties"]?.try(&.as_h?)
        required = Set(String).new
        if entries = schema["required"]?.try(&.as_a?)
          entries.each { |entry| required << name if name = entry.as_s? }
        end
        props.each do |name, prop|
          next if read_only_property?(prop)
          add_param(params, name.to_s, param_type, schema: request_schema(doc, prop, param_type),
            required: required.includes?(name.to_s))
        end
      end

      if all_of = schema["allOf"]?.try(&.as_a?)
        all_of.each { |s| collect_body_props_json(doc, s, param_type, params, seen) }
      end

      if one_of = schema["oneOf"]?.try(&.as_a?)
        one_of.each { |s| collect_body_props_json(doc, s, param_type, params, seen) }
      end

      if any_of = schema["anyOf"]?.try(&.as_a?)
        any_of.each { |s| collect_body_props_json(doc, s, param_type, params, seen) }
      end
    end

    private def collect_body_props_yaml(doc : SpecDoc(YAML::Any), schema : YAML::Any, param_type : String, params : Array(Param), seen : Set(String) = Set(String).new)
      return unless schema.as_h?
      if ref_node = schema[YAML::Any.new("$ref")]?
        if ref = ref_node.as_s?
          return unless seen.add?(ref_key(doc, ref))
          if resolved = resolve_ref_yaml(doc, ref)
            node, ref_doc = resolved
            collect_body_props_yaml(ref_doc, node, param_type, params, seen)
          end
        end
        return
      end

      if items_node = schema[YAML::Any.new("items")]?
        collect_body_props_yaml(doc, items_node, param_type, params, seen)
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
          all_of.each { |s| collect_body_props_yaml(doc, s, param_type, params, seen) }
        end
      end

      if one_of_node = schema[YAML::Any.new("oneOf")]?
        if one_of = one_of_node.as_a?
          one_of.each { |s| collect_body_props_yaml(doc, s, param_type, params, seen) }
        end
      end

      if any_of_node = schema[YAML::Any.new("anyOf")]?
        if any_of = any_of_node.as_a?
          any_of.each { |s| collect_body_props_yaml(doc, s, param_type, params, seen) }
        end
      end
    end

    # Maps an OAS2 parameter object onto Noir's Param types.
    # `consumes` lets body params pick form vs. json when the route advertises
    # `multipart/form-data` or `application/x-www-form-urlencoded`.
    private def param_type_for_body(consumes : Array(String)) : String
      form_media_type = consumes.any? do |c|
        media_type = c.downcase
        media_type.starts_with?("multipart/form-data") || media_type.starts_with?("application/x-www-form-urlencoded")
      end
      form_media_type ? "form" : "json"
    end

    # `seen` breaks a ref that leads back to itself, directly or through
    # another document.
    private def extract_param_json(doc : SpecDoc(JSON::Any), param_obj : JSON::Any, consumes : Array(String), params : Array(Param), seen : Set(String) = Set(String).new)
      # A `null` or scalar entry in a `parameters` list costs only itself.
      return unless param_obj.as_h?
      # Parameters can themselves be $ref'd.
      if ref = param_obj["$ref"]?.try(&.as_s?)
        return unless seen.add?(ref_key(doc, ref))
        if resolved = resolve_ref_json(doc, ref)
          node, ref_doc = resolved
          extract_param_json(ref_doc, node, consumes, params, seen)
        end
        return
      end

      name = param_obj["name"]?.try(&.as_s?) || ""
      location = param_obj["in"]?.try(&.as_s?) || ""
      case location
      when "body"
        if schema = param_obj["schema"]?
          collect_body_props_json(doc, schema, param_type_for_body(consumes), params)
        end
      else
        return if name.empty?
        case location
        when "path"
          add_param(params, name, "path", schema: request_schema(doc, param_obj, "path"), required: true) if @request_contract
        when "query"
          add_param(params, name, "query", schema: request_schema(doc, param_obj, "query"), required: param_obj["required"]?.try(&.as_bool?) || false)
        when "header"
          add_param(params, name, "header", schema: request_schema(doc, param_obj, "header"), required: param_obj["required"]?.try(&.as_bool?) || false)
        when "form", "formData"
          add_param(params, name, "form", schema: request_schema(doc, param_obj, "form"), required: param_obj["required"]?.try(&.as_bool?) || false)
        end
      end
    end

    private def extract_param_yaml(doc : SpecDoc(YAML::Any), param_obj : YAML::Any, consumes : Array(String), params : Array(Param), seen : Set(String) = Set(String).new)
      return unless param_obj.as_h?
      if ref_node = param_obj[YAML::Any.new("$ref")]?
        if ref = ref_node.as_s?
          return unless seen.add?(ref_key(doc, ref))
          if resolved = resolve_ref_yaml(doc, ref)
            node, ref_doc = resolved
            extract_param_yaml(ref_doc, node, consumes, params, seen)
          end
        end
        return
      end

      name = param_obj[YAML::Any.new("name")]?.try(&.as_s?) || ""
      location = param_obj[YAML::Any.new("in")]?.try(&.as_s?) || ""
      case location
      when "body"
        if schema = param_obj[YAML::Any.new("schema")]?
          collect_body_props_yaml(doc, schema, param_type_for_body(consumes), params)
        end
      else
        return if name.empty?
        case location
        when "path"
          add_param(params, name, "path", schema: request_schema(doc, param_obj, "path"), required: true) if @request_contract
        when "query"
          add_param(params, name, "query", schema: request_schema(doc, param_obj, "query"), required: param_obj["required"]?.try(&.as_bool?) || false)
        when "header"
          add_param(params, name, "header", schema: request_schema(doc, param_obj, "header"), required: param_obj["required"]?.try(&.as_bool?) || false)
        when "form", "formData"
          add_param(params, name, "form", schema: request_schema(doc, param_obj, "form"), required: param_obj["required"]?.try(&.as_bool?) || false)
        end
      end
    end

    # Builds `scheme name => Param` from OAS2 `securityDefinitions`. An `apiKey`
    # scheme is a concrete request parameter (header/query); `basic`/`oauth2`
    # ride on the `Authorization` header. Mirrors the Insomnia analyzer so a
    # documented requirement isn't a false negative.
    private def security_schemes_json(root : JSON::Any) : Hash(String, Param)
      result = {} of String => Param
      return result unless defs = root["securityDefinitions"]?.try(&.as_h?)
      defs.each do |name, obj|
        if param = security_scheme_param_json(obj)
          result[name.to_s] = param
        end
      end
      result
    end

    private def security_scheme_param_json(obj : JSON::Any) : Param?
      return unless obj_h = obj.as_h?
      case obj_h["type"]?.try(&.as_s?).try(&.downcase)
      when "apikey"
        name = obj_h["name"]?.try(&.as_s?) || ""
        return if name.empty?
        case obj_h["in"]?.try(&.as_s?)
        when "header" then Param.new(name, "", "header")
        when "query"  then Param.new(name, "", "query")
        end
      when "basic", "oauth2"
        Param.new("Authorization", "", "header")
      end
    end

    private def security_schemes_yaml(root : YAML::Any) : Hash(String, Param)
      result = {} of String => Param
      return result unless defs = root[YAML::Any.new("securityDefinitions")]?.try(&.as_h?)
      defs.each do |name, obj|
        if param = security_scheme_param_yaml(obj)
          result[name.to_s] = param
        end
      end
      result
    end

    private def security_scheme_param_yaml(obj : YAML::Any) : Param?
      return unless obj_h = obj.as_h?
      case obj_h[YAML::Any.new("type")]?.try(&.as_s?).try(&.downcase)
      when "apikey"
        name = obj_h[YAML::Any.new("name")]?.try(&.as_s?) || ""
        return if name.empty?
        case obj_h[YAML::Any.new("in")]?.try(&.as_s?)
        when "header" then Param.new(name, "", "header")
        when "query"  then Param.new(name, "", "query")
        end
      when "basic", "oauth2"
        Param.new("Authorization", "", "header")
      end
    end

    private def consumes_json(root : JSON::Any, method_obj : JSON::Any) : Array(String)
      list = [] of String
      if method_consumes = method_obj["consumes"]?.try(&.as_a?)
        method_consumes.each { |c| list << c.to_s }
      elsif global = root["consumes"]?.try(&.as_a?)
        global.each { |c| list << c.to_s }
      end
      list
    end

    private def consumes_yaml(root : YAML::Any, method_obj : YAML::Any) : Array(String)
      list = [] of String
      if method_consumes_node = method_obj[YAML::Any.new("consumes")]?
        if arr = method_consumes_node.as_a?
          arr.each { |c| list << c.to_s }
        end
      elsif global_node = root[YAML::Any.new("consumes")]?
        if arr = global_node.as_a?
          arr.each { |c| list << c.to_s }
        end
      end
      list
    end

    def analyze
      each_spec_file(Noir::LocatorKeys::SWAGGER_JSON) do |path|
        content = read_file_content(path)
        process_document(path, content, parse_json_lenient(content))
      end
      each_spec_file(Noir::LocatorKeys::SWAGGER_YAML) do |path|
        content = read_file_content(path)
        process_document(path, content, parse_spec_yaml(content))
      end
      @result
    end

    private def process_document(swagger_json : String, content : String, json_obj : JSON::Any)
      details = Details.new(PathInfo.new(swagger_json))
      line_index = Noir::SpecLineIndex.json(content, "paths")
      base_path = ""
      begin
        unless json_obj["basePath"].to_s.empty?
          base_path = json_obj["basePath"].to_s
        end
      rescue e
        @logger.debug "Exception of #{swagger_json}/basePath"
        @logger.debug_sub e
      end

      # `basePath`, `consumes` and `securityDefinitions` stay bound to the
      # entry document below: they are document-level declarations, and a file
      # the `paths` map refs is a fragment of this document, not one of its
      # own. Only the path items and what hangs off them travel.
      doc = SpecDoc.new(json_obj, swagger_json)
      schemes = security_schemes_json(json_obj)
      defined_schemes = defined_security_schemes(json_obj["securityDefinitions"]?)
      global_security = json_obj["security"]?
      begin
        paths = openapi_paths(doc)
        paths.each do |path, path_obj|
          # The Paths Object also permits specification extensions (`x-*`).
          # They are metadata, even when their value happens to look like a
          # Path Item; only slash-prefixed keys identify request paths.
          next unless path.starts_with?('/')
          path_item, item_doc = resolve_path_item_json(doc, path_obj)
          # A Path Item that did not resolve to a mapping costs itself and
          # nothing else: `as_h` on it would raise past this loop and take
          # every path after it with it.
          next unless path_item_h = path_item.as_h?

          path_level_params = [] of JSON::Any
          if shared = path_item_h["parameters"]?.try(&.as_a?)
            path_level_params.concat(shared)
          end

          path_item_h.each do |method, method_obj|
            next unless HTTP_METHODS.includes?(method.to_s.downcase)
            # The operation's own params live in the file a `$ref` names.
            method_obj, op_doc = resolve_path_item_json(item_doc, method_obj)
            # `get: null` declares no operation; it was always dropped, and
            # recording it as a skip would fail `--strict` for nothing.
            next unless method_obj.as_h?
            params = [] of Param
            consumes = consumes_json(json_obj, method_obj)
            path_level_params.each do |param_obj|
              extract_param_json(item_doc, param_obj, consumes, params)
            end

            if method_params = method_obj["parameters"]?.try(&.as_a?)
              operation_params = @request_contract ? [] of Param : params
              method_params.each do |param_obj|
                extract_param_json(op_doc, param_obj, consumes, operation_params)
              end
              override_inherited_params(params, operation_params) if @request_contract
            end

            effective_security = global_security
            if method_obj_h = method_obj.as_h?
              effective_security = method_obj_h["security"] if method_obj_h.has_key?("security")
            end
            apply_security(effective_security, schemes, params)

            op_details = operation_details(details, line_index, ["paths", path, method])
            push_operation(join_base_path(base_path, path), method.upcase, params, op_details, effective_security,
              !declares_security?(method_obj), defined_schemes)
          rescue e
            record_skipped_entry(swagger_json, "#{method.to_s.upcase} #{path}", e)
          end
        rescue e
          record_skipped_entry(swagger_json, "path item #{path}", e)
        end
      rescue e
        record_skipped_entry(doc.path, "paths", e)
      end
    end

    private def process_document(swagger_yaml : String, content : String, yaml_obj : YAML::Any)
      details = Details.new(PathInfo.new(swagger_yaml))
      line_index = Noir::SpecLineIndex.yaml(content, "paths")
      base_path = ""
      begin
        unless yaml_obj["basePath"].to_s.empty?
          base_path = yaml_obj["basePath"].to_s
        end
      rescue e
        @logger.debug "Exception of #{swagger_yaml}/basePath"
        @logger.debug_sub e
      end

      # See the JSON overload on why the document-level declarations keep reading
      # from the entry document.
      doc = SpecDoc.new(yaml_obj, swagger_yaml)
      schemes = security_schemes_yaml(yaml_obj)
      defined_schemes = defined_security_schemes(yaml_obj[YAML::Any.new("securityDefinitions")]?)
      global_security = yaml_obj[YAML::Any.new("security")]?
      begin
        paths = openapi_paths(doc)
        paths.each do |path, path_obj|
          # The Paths Object also permits specification extensions (`x-*`).
          # They are metadata, even when their value happens to look like a
          # Path Item; only slash-prefixed keys identify request paths.
          next unless path.to_s.starts_with?('/')
          path_item, item_doc = resolve_path_item_yaml(doc, path_obj)
          # See the JSON overload: a Path Item that is not a mapping must not
          # take the paths after it down with it.
          next unless path_item_h = path_item.as_h?

          path_level_params = [] of YAML::Any
          if shared_node = path_item_h[YAML::Any.new("parameters")]?
            if shared = shared_node.as_a?
              path_level_params.concat(shared)
            end
          end

          path_item_h.each do |method, method_obj|
            next unless HTTP_METHODS.includes?(method.to_s.downcase)
            # The operation's own params live in the file a `$ref` names.
            method_obj, op_doc = resolve_path_item_yaml(item_doc, method_obj)
            # `get: null` declares no operation; it was always dropped, and
            # recording it as a skip would fail `--strict` for nothing.
            next unless method_obj.as_h?
            params = [] of Param
            consumes = consumes_yaml(yaml_obj, method_obj)
            path_level_params.each do |param_obj|
              extract_param_yaml(item_doc, param_obj, consumes, params)
            end

            if method_params_node = method_obj[YAML::Any.new("parameters")]?
              if method_params = method_params_node.as_a?
                operation_params = @request_contract ? [] of Param : params
                method_params.each do |param_obj|
                  extract_param_yaml(op_doc, param_obj, consumes, operation_params)
                end
                override_inherited_params(params, operation_params) if @request_contract
              end
            end

            effective_security = global_security
            if method_obj_h = method_obj.as_h?
              effective_security = method_obj_h[YAML::Any.new("security")] if method_obj_h.has_key?(YAML::Any.new("security"))
            end
            apply_security(effective_security, schemes, params)

            op_details = operation_details(details, line_index, ["paths", path.to_s, method.to_s])
            push_operation(join_base_path(base_path, path.to_s), method.to_s.upcase, params, op_details, effective_security,
              !declares_security?(method_obj), defined_schemes)
          rescue e
            record_skipped_entry(swagger_yaml, "#{method.to_s.upcase} #{path}", e)
          end
        rescue e
          record_skipped_entry(swagger_yaml, "path item #{path}", e)
        end
      rescue e
        record_skipped_entry(doc.path, "paths", e)
      end
    end
  end
end
