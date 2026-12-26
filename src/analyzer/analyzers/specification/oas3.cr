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

    # A recursive property keeps its name and required flag, but does
    # not repeat the ancestor's fields. A sibling can use the same model
    # independently. Cached shapes must respect the same ancestor path.
    @json_schema_types = false
    @active_schema_refs = Set(String).new

    protected def request_schema_cache_key(doc : SpecDoc, ref : String, location : String, depth : Int32) : String
      "#{@json_schema_types}\u0000#{location}\u0000#{depth}\u0000#{@active_schema_refs.join('\u0001')}"
    end

    # Nested objects and array elements use the same composition rules as
    # the request root. Keep their fields on their own ParamSchema and
    # retain the normal scalar/array handling for non-object alternatives.
    protected def request_schema(doc : SpecDoc(T), schema : T, location : String, depth : Int32 = 0) : ParamSchema? forall T
      return if depth > 8 || schema.as_h?.nil?
      if ref = schema["$ref"]?.try(&.as_s?)
        key = schema_ref_key(doc, ref)
        return unless @active_schema_refs.add?(key)
        begin
          target = super(doc, schema, location, depth)
          # A 3.1 reference can have adjacent constraints. Never narrow
          # the shared cached schema itself.
          return target && @json_schema_types ? constrain_values(target, schema) : target
        ensure
          @active_schema_refs.delete(key)
        end
      end
      nullable = !@json_schema_types && schema["nullable"]?.try(&.as_bool?) == true
      if types = request_type_list(schema)
        return if types.empty?
        nullable = !!types.delete("null")
        return constrain_values(ParamSchema.new("null"), schema) if types.empty?
        types.delete("integer") if types.includes?("number")
        types.sort!
        primary = types.find(&.in?("array", "object")) || types.first
        result = typed_request_schema(doc, schema, location, depth, primary)
        union = types if types.size > 1
      end

      if {"allOf", "oneOf", "anyOf"}.any? { |keyword| schema[keyword]?.try(&.as_a?) }
        if @json_schema_types
          alternatives = schema["anyOf"]?.try(&.as_a?) || schema["oneOf"]?.try(&.as_a?)
          if alternatives && alternatives.any? { |branch| null_branch?(branch) }
            nullable = true unless schema["type"]?
            concrete = alternatives.reject { |branch| null_branch?(branch) }
            if concrete.size == 1 && !schema["properties"]? && !schema["allOf"]? && !schema["type"]?
              result = request_schema(doc, concrete.first, location, depth + 1)
              return unless result
              # With oneOf a null matching both branches is invalid.
              nullable = !(schema["oneOf"]? && result.nullable)
              return constrain_values(result, schema, nullable)
            end
          end
        end
        children = [] of Param
        collect_body_fields(doc, schema, location, children, depth + 1)
        result = ParamSchema.new("object", properties: children) unless children.empty?
      end
      result ||= super(doc, schema, location, depth)
      if !result && @json_schema_types && (constant = schema["const"]?)
        result = scalar_type(constant.raw).try { |type| ParamSchema.new(type) }
      end
      return unless result
      constrain_values(result, schema, nullable, union)
    end

    private def scalar_type(value) : String?
      case value
      when String  then "string"
      when Int64   then "integer"
      when Float64 then "number"
      when Bool    then "boolean"
      when Nil     then "null"
      end
    end

    private def accepts_scalar?(type, value) : Bool
      return true if type == "number" && value.is_a?(Int64)
      return true if type == "integer" && value.is_a?(Float64) && value == value.floor
      scalar_type(value) == type
    end

    # Apply only exclusions we can evaluate completely. For example,
    # not: {type: string, enum: [x, null]} does not exclude null.
    private def excludes_value?(rule, value) : Bool
      fields = rule.as_h? || return false
      return false if fields.empty? || !fields.keys.all?(&.to_s.in?("type", "enum", "const"))
      if type = rule["type"]?
        names = type.as_a? || [type]
        return false unless names.any? { |name| accepts_scalar?(name.as_s?, value) }
      end
      if list = rule["enum"]?
        return false unless list.as_a?.try(&.any? { |item| item.raw == value })
      end
      if constant = rule["const"]?
        return false unless @json_schema_types && constant.raw == value
      end
      true
    end

    private def constrain_values(shape : ParamSchema, schema, nullable = shape.nullable == true, union = shape.types) : ParamSchema?
      if !schema["enum"]? && !schema["not"]? && !schema["const"]? && union == shape.types && nullable == (shape.nullable == true)
        return shape
      end
      values = shape.enum_values
      allowed = union || [shape.data_type]
      nullable ||= shape.data_type == "null"
      if list = schema["enum"]?.try(&.as_a?)
        nullable &&= list.any?(&.raw.nil?)
        if list.all? { |item| item.raw.nil? || item.raw.is_a?(ParamSchema::Scalar) }
          choices = list.compact_map { |item| item.raw.as?(ParamSchema::Scalar) }
          values = values ? values & choices : choices
        end
      end
      if @json_schema_types && (constant = schema["const"]?)
        value = constant.raw
        if value.nil?
          return if schema["not"]?.try { |rule| excludes_value?(rule, nil) }
          return nullable ? ParamSchema.new("null") : nil
        elsif value.is_a?(ParamSchema::Scalar)
          nullable = false
          return if values && !values.includes?(value)
          values = [value] of ParamSchema::Scalar
        end
      end
      if exclusion = schema["not"]?
        nullable = false if excludes_value?(exclusion, nil)
        values = values.try &.reject { |item| excludes_value?(exclusion, item) }
      end
      if values
        values = values.select { |item| allowed.any? { |type| accepts_scalar?(type, item) } }
        return nullable ? ParamSchema.new("null") : nil if values.empty?
      end
      return nullable ? shape : nil if shape.data_type == "null"
      return shape if values == shape.enum_values && nullable == (shape.nullable == true) && union == shape.types
      ParamSchema.new(shape.data_type, enum_values: values, properties: shape.properties, items: shape.items,
        nullable: nullable ? true : nil, types: union)
    end

    # OpenAPI 3.0 has no type lists. Its equivalent anyOf of simple
    # scalar types also occurs when reading a 3.0 export back in.
    private def request_type_list(schema) : Array(String)?
      if @json_schema_types && (list = schema["type"]?.try(&.as_a?))
        types = list.compact_map(&.as_s?)
        return [] of String unless types.size == list.size && types.all?(&.in?("object", "array", "string", "number", "integer", "boolean", "null"))
        return types.uniq!
      end
      return if schema["type"]? || schema["properties"]? || schema["allOf"]? || schema["oneOf"]?
      if @json_schema_types && !schema["anyOf"]? && (list = schema["enum"]?.try(&.as_a?))
        inferred = list.compact_map { |item| scalar_type(item.raw) }
        return inferred.uniq! if inferred.size == list.size
      end
      branches = schema["anyOf"]?.try(&.as_a?) || return
      return if branches.size < 2
      types = [] of String
      branches.each do |branch|
        fields = branch.as_h? || return
        return unless fields.keys.all?(&.to_s.in?("type", "nullable"))
        type = branch["type"]?.try(&.as_s?) || return
        return unless type.in?("string", "number", "integer", "boolean", "null")
        types << type
        types << "null" if !@json_schema_types && branch["nullable"]?.try(&.as_bool?) == true
      end
      types.uniq!
    end

    private def null_branch?(branch) : Bool
      !!branch.as_h? && branch["type"]?.try(&.as_s?) == "null"
    end

    private def nullable_schema(shape : ParamSchema) : ParamSchema
      ParamSchema.new(shape.data_type, enum_values: shape.enum_values, properties: shape.properties,
        items: shape.items, nullable: true, types: shape.types)
    end

    # Properties are possible inputs across every branch. A field is
    # required by an alternative only if every choice requires it.
    private def collect_body_fields(doc : SpecDoc(T), schema : T, param_type : String, params : Array(Param), depth : Int32 = 0) : Nil forall T
      start = params.size
      required = collect_schema_props(doc, schema, param_type, params, {} of String => Set(String), depth)
      (start...params.size).each do |index|
        param = params[index]
        param.required = required.includes?(param.name)
        params[index] = param
      end
    end

    private def collect_schema_props(doc : SpecDoc(T), schema : T, param_type : String, params : Array(Param),
                                     refs : Hash(String, Set(String)), depth : Int32, schema_ref : String? = nil,
                                     previous : Range(Int32, Int32)? = nil) : Set(String) forall T
      return Set(String).new unless schema.as_h?
      if ref = schema["$ref"]?.try(&.as_s?)
        return follow_schema_ref(doc, ref, param_type, params, refs, depth, previous)
      end

      required = string_set(schema["required"]?)
      if depth == 0 && (items = schema["items"]?)
        required.concat(collect_schema_props(doc, items, param_type, params, refs, depth, previous: previous))
      end
      schema["properties"]?.try(&.as_h?).try &.each do |name, prop|
        next if read_only_property?(prop)
        child = request_schema(doc, prop, param_type, depth)
        if previous && (index = previous.find { |i| params[i].name == name.to_s })
          param = params[index]
          param.schema = choice_schema(param.schema, child)
          params[index] = param
        else
          add_param(params, name.to_s, param_type, schema: child)
        end
      end
      schema["allOf"]?.try(&.as_a?).try &.each do |branch|
        required.concat(collect_schema_props(doc, branch, param_type, params, refs, depth, previous: previous))
      end
      {"oneOf", "anyOf"}.each do |key|
        next unless branches = schema[key]?.try(&.as_a?)
        common = nil
        start = params.size
        branches.each do |branch|
          # A null value has no fields and does not make fields optional
          # when the value is an object.
          next if @json_schema_types && null_branch?(branch)
          choices = start...params.size
          names = collect_schema_props(doc, branch, param_type, params, refs, depth, previous: choices)
          common = common ? common & names : names
        end
        required.concat(common) if common
      end
      collect_discriminator_subtypes(doc, schema, param_type, params, refs, schema_ref) if depth == 0
      required
    end

    # Keep only constraints valid for both alternatives. ParamSchema
    # describes one type, so incompatible types leave the field untyped.
    # Never mutate a shared component while combining alternatives.
    private def choice_schema(left : ParamSchema?, right : ParamSchema?) : ParamSchema?
      return unless left && right
      return left if left.same?(right)
      return nullable_schema(right) if left.data_type == "null"
      return nullable_schema(left) if right.data_type == "null"
      return unless left.types == right.types
      type = left.data_type
      if type != right.data_type
        return unless type.in?("number", "integer") && right.data_type.in?("number", "integer")
        type = "number"
      end
      if (a = left.enum_values) && (b = right.enum_values)
        values = a | b
      end
      items = choice_schema(left.items, right.items) if type == "array"
      if type == "object" && (left.properties || right.properties)
        fields = choice_fields(left.properties || [] of Param, right.properties || [] of Param)
      end
      ParamSchema.new(type, enum_values: values, properties: fields, items: items,
        nullable: left.nullable || right.nullable, types: left.types)
    end

    private def choice_fields(left : Array(Param), right : Array(Param)) : Array(Param)
      remaining = right.to_h { |field| {field.name, field} }
      fields = left.map do |field|
        other = remaining.delete(field.name)
        field.required = field.required == true && other.try(&.required) == true
        field.schema = choice_schema(field.schema, other.schema) if other
        field
      end
      remaining.each_value do |field|
        field.required = false
        fields << field
      end
      fields
    end

    # Cache the constraints as well as the visit. Two alternatives can
    # inherit the same required properties through a shared reference.
    private def follow_schema_ref(doc : SpecDoc(T), ref : String, param_type : String, params : Array(Param),
                                  refs : Hash(String, Set(String)), depth : Int32 = 0,
                                  previous : Range(Int32, Int32)? = nil) : Set(String) forall T
      key = schema_ref_key(doc, ref)
      return refs[key] if refs.has_key?(key)
      refs[key] = Set(String).new
      return refs[key] unless @active_schema_refs.add?(key)
      begin
        if resolved = resolve_request_schema(doc, ref)
          node, ref_doc = resolved
          refs[key] = collect_schema_props(ref_doc, node, param_type, params, refs, depth, ref, previous)
        end
      ensure
        @active_schema_refs.delete(key)
      end
      refs[key]
    end

    private def collect_discriminator_subtypes(doc : SpecDoc(JSON::Any), schema : JSON::Any, param_type : String, params : Array(Param), refs : Hash(String, Set(String)), schema_ref : String?) : Nil
      return unless disc = schema["discriminator"]?.try(&.as_h?)
      mapped = [] of String
      if mapping = disc["mapping"]?.try(&.as_h?)
        mapping.each_value do |target|
          next unless ref = target.as_s?
          mapped << ref
          follow_schema_ref(doc, ref, param_type, params, refs)
        end
      end
      return unless base = schema_ref
      implicit_subtype_refs_json(doc, base, mapped).each do |ref|
        follow_schema_ref(doc, ref, param_type, params, refs)
      end
    end

    private def collect_discriminator_subtypes(doc : SpecDoc(YAML::Any), schema : YAML::Any, param_type : String, params : Array(Param), refs : Hash(String, Set(String)), schema_ref : String?) : Nil
      return unless disc = schema[YAML::Any.new("discriminator")]?.try(&.as_h?)
      mapped = [] of String
      if mapping = disc[YAML::Any.new("mapping")]?.try(&.as_h?)
        mapping.each_value do |target|
          next unless ref = target.as_s?
          mapped << ref
          follow_schema_ref(doc, ref, param_type, params, refs)
        end
      end
      return unless base = schema_ref
      implicit_subtype_refs_yaml(doc, base, mapped).each do |ref|
        follow_schema_ref(doc, ref, param_type, params, refs)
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
      seen_children = {} of String => Set(String)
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
            parent_key = schema_ref_key(doc, parent_ref)
            known_children = seen_children[parent_key] ||= Set(String).new
            next unless known_children.add?(child_ref)
            (index[parent_key] ||= [] of String) << child_ref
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
      seen_children = {} of String => Set(String)
      schemas = doc.root[YAML::Any.new("components")]?.try(&.[YAML::Any.new("schemas")]?).try(&.as_h?)
      if schemas
        schemas.each do |name, schema|
          next unless schema.as_h?
          child_ref = "#/components/schemas/#{schema_ref_name(name.to_s)}"
          next unless parts = schema[YAML::Any.new("allOf")]?.try(&.as_a?)
          parts.each do |part|
            parent_ref = part.as_h?.try(&.[YAML::Any.new("$ref")]?).try(&.as_s?)
            next unless parent_ref
            parent_key = schema_ref_key(doc, parent_ref)
            known_children = seen_children[parent_key] ||= Set(String).new
            next unless known_children.add?(child_ref)
            (index[parent_key] ||= [] of String) << child_ref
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
          collect_body_fields(doc, schema, param_type, params)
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
          collect_body_fields(doc, schema_node, param_type, params)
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
      @json_schema_types = root["openapi"]?.try(&.as_s?).try(&.starts_with?("3.0.")) == false
      process_paths_json(SpecDoc.new(root, path), document_base(root, path), Details.new(PathInfo.new(path)),
        Noir::SpecLineIndex.json(content, "paths"))
    end

    private def process_document(path, content, root : YAML::Any)
      @json_schema_types = root["openapi"]?.try(&.as_s?).try(&.starts_with?("3.0.")) == false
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
