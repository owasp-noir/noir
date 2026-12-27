require "../ext/tree_sitter/tree_sitter"
require "../models/endpoint"
require "../models/code_locator"
require "./extraction_result_cache"
require "./import_graph"
require "./java_route_extractor_ts"
require "../utils/text_file"
require "../utils/jvm_literal"
require "../utils/jackson_naming"
require "./jvm_ts_helpers"
require "./java_json_schema"
require "./java_form_binding"

module Noir
  # Tree-sitter-backed parameter extractor for Java/Spring.
  #
  # Pairs with `TreeSitterJavaRouteExtractor`: after the route
  # discovery pass tells us which methods are routes, this module
  # walks the matching `method_declaration` to extract request
  # parameters from `@RequestParam` / `@RequestBody` / `@RequestHeader`
  # / `@CookieValue` / `@PathVariable` annotations, primitive typed args,
  # `HttpServletRequest` body scans, and user-defined DTO fields.
  #
  # DTO resolution is caller-provided (`class_fields` map) so the same
  # extractor works whether fields come from a same-file scan, a same-
  # package Dir.glob, or a cross-file import resolver. Keeping that
  # concern out of here keeps the extractor source-scoped and testable.
  module TreeSitterJavaParameterExtractor
    extend self
    extend JvmTsHelpers::JavaStringLiterals
    extend JvmTsHelpers::Modifiers

    # Primitive / stdlib types whose name we emit directly as a
    # parameter. Everything else is looked up in `class_fields` for
    # DTO expansion.
    PRIMITIVE_TYPES = Set{"long", "int", "integer", "char", "boolean", "string", "multipartfile"}

    # Scalar types Spring binds directly from a single request value
    # (query string, form field, or — when annotated — path segment).
    # Superset of `PRIMITIVE_TYPES`: covers the remaining numeric/date
    # wrappers and `MultipartFile` so an un-annotated `Integer[] ids` or
    # `BigDecimal amount` handler argument surfaces as a parameter
    # instead of being silently dropped. Array (`Integer[]`), varargs,
    # and single-type-argument collection forms (`List<Long>`,
    # `Optional<String>`) all reduce to their element type before lookup
    # via `parameter_kind`. Framework argument-resolver types (Model,
    # HttpServletRequest, Pageable, Authentication, Principal,
    # BindingResult, …) are deliberately absent — they are resolved by
    # Spring, not bound from one request value. (`HttpServletRequest` and
    # `Pageable` still surface what they read; see `emit_param_for`.)
    SIMPLE_PARAM_TYPES = Set{
      "long", "int", "short", "byte", "double", "float", "boolean", "char",
      "Long", "Integer", "Short", "Byte", "Double", "Float", "Boolean", "Character",
      "String", "BigDecimal", "BigInteger", "Number", "UUID", "Date", "LocalDate",
      "LocalDateTime", "LocalTime", "Instant",
    }

    # Parameter annotations whose value is supplied by a Spring argument
    # resolver, not bound from the HTTP request the client controls. A
    # parameter carrying one of these is NOT an attack-surface input even
    # when its type is a bindable DTO (the classic `@AuthenticationPrincipal
    # User user`), so it must be excluded from the un-annotated
    # implicit-binding path. Validation annotations (`@Valid`, `@Min`, …)
    # are intentionally absent — they leave binding semantics untouched.
    INJECTED_PARAM_ANNOTATIONS = Set{
      "AuthenticationPrincipal", "CurrentUser", "CurrentSecurityContext",
      "SessionAttribute", "RequestAttribute",
    }

    # Subset of servlet types whose method body is scanned for
    # `request.getParameter("x")` / `request.getHeader("x")` calls.
    SERVLET_REQUEST_TYPES = Set{"HttpServletRequest", "jakarta.servlet.http.HttpServletRequest", "javax.servlet.http.HttpServletRequest"}

    # Qualified types Spring fills from a multipart part:
    # always the request body, whatever the annotation or verb.
    MULTIPART_TYPES = Set{"org.springframework.web.multipart.MultipartFile", "jakarta.servlet.http.Part", "javax.servlet.http.Part"}

    # An unnamed query map or a header map gathers every request value.
    # Named query maps and multipart maps each bind one value instead.
    MAP_LIKE_TYPES = Set{"Map", "HashMap", "LinkedHashMap", "TreeMap", "SortedMap", "NavigableMap", "MultiValueMap", "LinkedMultiValueMap", "HttpHeaders"}

    # Lookups by key on one of those maps (`params.get("key")`,
    # `headers.getFirst("X-Trace")`).
    MAP_ACCESSORS = {"get", "getFirst", "getOrDefault", "containsKey", "getValuesAsList"}

    # Request parameters `PageableHandlerMethodArgumentResolver` reads.
    PAGEABLE_PARAMS = {"page", "size", "sort"}

    # Spring `HttpHeaders` constant → canonical header name. Matches
    # the table the legacy analyzer maintained; necessary because
    # tree-sitter reports the constant as a `field_access` node
    # (e.g. `HttpHeaders.AUTHORIZATION`), not the string value.
    HTTP_HEADER_SPECIAL_CASES = {
      "Content-Md5"      => "Content-MD5",
      "Dnt"              => "DNT",
      "Etag"             => "ETag",
      "Te"               => "TE",
      "Www-Authenticate" => "WWW-Authenticate",
      "X-Frame-Options"  => "X-Frame-Options",
      "X-Xss-Protection" => "X-XSS-Protection",
    }

    # A Java `import` declaration. `wildcard` is true for star imports
    # (`import com.foo.*;`) which fan out to every `.java` in the
    # resolved directory.
    # Alias the shared import-graph type so existing call sites stay
    # ergonomic while the cross-file traversal logic lives in
    # `Noir::ImportGraph` (#1107).
    alias ImportDecl = Noir::ImportGraph::ImportRef

    struct FieldInfo
      # The bean property Spring binds: the declared field name, except
      # `boolean isFoo`, whose accessors make it `foo`.
      getter name : String
      # The declared Java field name, which Gson reads JSON by.
      getter field_name : String
      getter access_modifier : String # "public", "private", "protected", ""
      getter? has_setter : Bool
      getter init_value : String # "" when no initializer
      # Wire name in a JSON body: `@JsonProperty("display_name")`, else
      # `name` (or its `@JsonNaming` translation).
      property json_name : String
      # The JSON key is settled by `@JsonProperty` or the class `@JsonNaming`;
      # the module-wide Jackson default leaves it alone.
      property? json_name_fixed : Bool = false
      # The declaring class's `@JsonRootName`: the key the body is wrapped
      # in under `UNWRAP_ROOT_VALUE`.
      property json_root : String? = nil
      # Declared binding type without comments and type-use annotations (`Pager`, `MultipartFile[]`), "" when unknown.
      getter type_name : String
      # Jackson `@JsonUnwrapped(prefix, suffix)`: the field has no key of its
      # own, its type's properties sit inline in the parent object.
      # `TreeSitterJavaDtoIndex` replaces such a field with those properties.
      # A nil affix was written as something other than a string literal.
      getter unwrap : {String?, String?}?
      # Jackson `@JsonIgnore` on the field or one of its accessors, or a
      # `transient` field nothing else names: a JSON body never binds it. Form/query binding (`WebDataBinder`) ignores
      # Jackson annotations, so it still binds there.
      property? json_ignored : Bool
      getter? record_component : Bool

      def initialize(@name, @access_modifier, @has_setter, @init_value, json_name : String? = nil, @type_name = "",
                     @unwrap = nil, @json_ignored = false, field_name : String? = nil, @record_component = false)
        @field_name = field_name || @name
        @json_name = json_name || @name
        @json_name_fixed = !json_name.nil?
      end

      # Jackson renames apply to JSON bodies only; form/query binding goes
      # through Spring's `WebDataBinder`, which uses the Java name.
      def name_for(format : String) : String
        format == "json" ? @json_name : @name
      end
    end

    private struct ModelAttributeSupplier
      getter name : String
      getter type_name : String

      def initialize(@name, @type_name)
      end
    end

    # Scan top-level and member classes and records in
    # `source` and return `{class_name => [FieldInfo]}`. Only classes
    # with at least one field appear; setter detection walks sibling
    # `method_declaration`s looking for `setFoo(...)`.
    def extract_class_fields(source : String) : Hash(String, Array(FieldInfo))
      results = Hash(String, Array(FieldInfo)).new
      Noir::TreeSitter.parse_java(source) do |root|
        results = extract_class_fields_from(root, source)
      end
      results
    end

    # `_from(root, source)` variants accept a pre-parsed root node so
    # callers (typically the Spring analyzer) can amortise the
    # tree-sitter parse across multiple extractions on the same file
    # — `extract_routes_from`, `extract_consumes_from`,
    # `extract_method_parameters_from`, and the rest can all share a
    # single `Noir::TreeSitter.parse_java` block. Tree lifetime is
    # the caller's responsibility (it must keep `root` valid by
    # staying inside the `parse_java` block while these are invoked).
    def extract_class_fields_from(root : LibTreeSitter::TSNode, source : String) : Hash(String, Array(FieldInfo))
      results = Hash(String, Array(FieldInfo)).new
      walk_dto_types(root) do |decl|
        next unless name_node = Noir::TreeSitter.field(decl, "name")
        record = Noir::TreeSitter.node_type(decl) == "record_declaration"
        if record
          fields = collect_record_fields(decl, source)
        else
          next unless body = Noir::TreeSitter.field(decl, "body")
          constructor = !!annotation_node_on(decl, source, "Value")
          setter = annotation_node_on(decl, source, "Setter")
          bean_setters = setter ? public_setter?(setter, source) : !!annotation_node_on(decl, source, "Data")
          fields = collect_class_fields(body, source, constructor, bean_setters)
        end
        next if fields.empty?
        fields = apply_json_naming(fields, json_naming_of(decl, source), json_root_of(decl, source))
        fields = apply_json_ignore_properties(fields, decl, source)
        type_keys(decl, Noir::TreeSitter.node_text(name_node, source), source).each do |key|
          results[key] = fields unless record && results.has_key?(key)
        end
      end
      results
    end

    # Apply a class-level Jackson naming strategy to the fields that have no
    # explicit `@JsonProperty`, and mark every field settled either way.
    # `root` is the class's `@JsonRootName`.
    def apply_json_naming(fields : Array(FieldInfo), strategy : String?, root : String? = nil) : Array(FieldInfo)
      return fields unless strategy || root
      fields.map do |field|
        if strategy
          field.json_name = Noir::JacksonNaming.translate(field.name, strategy) unless field.json_name_fixed?
          field.json_name_fixed = true
        end
        field.json_root = root
        field
      end
    end

    # A class-level `@JsonIgnoreProperties({"a", "b"})` names JSON keys a body
    # never binds. Matched against the wire name, after any `@JsonNaming`.
    private def apply_json_ignore_properties(fields : Array(FieldInfo), decl : LibTreeSitter::TSNode, source : String) : Array(FieldInfo)
      ignored = json_ignored_properties(decl, source)
      return fields if ignored.nil? || ignored.empty?
      fields.map! do |field|
        field.json_ignored = true if ignored.includes?(field.json_name)
        field
      end
    end

    # The keys of a `@JsonIgnoreProperties` on a class: every string literal
    # in its arguments, the only String-valued attribute being `value`.
    # `allowSetters = true` still reads them from a request body.
    private def json_ignored_properties(decl : LibTreeSitter::TSNode, source : String) : Set(String)?
      return unless ann = annotation_node_on(decl, source, "JsonIgnoreProperties")
      return if annotation_value(ann, source, "allowSetters").try { |value| Noir::TreeSitter.node_type(value) == "true" }
      return unless args = annotation_value(ann, source)
      names = Set(String).new
      case Noir::TreeSitter.node_type(args)
      when "string_literal"
        names << decode_string_literal(args, source)
      when "element_value_array_initializer"
        Noir::TreeSitter.each_named_child(args) do |node|
          names << decode_string_literal(node, source) if Noir::TreeSitter.node_type(node) == "string_literal"
        end
      end
      names
    end

    private def json_naming_of(decl : LibTreeSitter::TSNode, source : String) : String?
      return unless ann = annotation_node_on(decl, source, "JsonNaming")
      value = annotation_value(ann, source) || return
      return unless Noir::TreeSitter.node_type(value) == "class_literal"
      type = Noir::TreeSitter.first_named_child(value) || return
      Noir::JacksonNaming.strategy(Noir::TreeSitter.node_text(type, source))
    end

    private def json_root_of(decl : LibTreeSitter::TSNode, source : String) : String?
      return unless ann = annotation_node_on(decl, source, "JsonRootName")
      annotation_string_arg(ann, source).presence
    end

    # Only top-level and member types are visible to other declarations.
    # Skip method bodies, initializers and anonymous classes entirely.
    private def walk_dto_types(node : LibTreeSitter::TSNode, &block : LibTreeSitter::TSNode ->)
      Noir::TreeSitter.each_named_child(node) do |child|
        case kind = Noir::TreeSitter.node_type(child)
        when .in?(TYPE_DECLARATIONS)
          block.call(child) if kind == "class_declaration" || kind == "record_declaration"
          if body = Noir::TreeSitter.field(child, "body")
            walk_dto_types(body, &block)
          end
        when "enum_body_declarations", "ERROR"
          walk_dto_types(child, &block)
        end
      end
    end

    # Varargs have a variable_declarator child and represent one array.
    private def parameter_declaration(param : LibTreeSitter::TSNode, source : String) : Tuple(String, String)?
      case Noir::TreeSitter.node_type(param)
      when "formal_parameter"
        name_node = Noir::TreeSitter.field(param, "name")
        type_node = Noir::TreeSitter.field(param, "type") || return
        type_name = binding_type(type_node, source)
      when "spread_parameter"
        name_node = nil
        type_name = ""
        Noir::TreeSitter.each_named_child(param) do |child|
          case Noir::TreeSitter.node_type(child)
          when "variable_declarator"
            name_node = Noir::TreeSitter.field(child, "name")
          when "modifiers", "line_comment", "block_comment", "annotation", "marker_annotation"
            next
          else
            type_name = binding_type(child, source) + "[]"
          end
        end
      else
        return
      end
      return unless name_node
      {Noir::TreeSitter.node_text(name_node, source), type_name}
    end

    # Record components include a possible trailing varargs array. The
    # canonical constructor makes every one settable from a request, so
    # they bind regardless of HTTP method or content type.
    private def collect_record_fields(decl : LibTreeSitter::TSNode, source : String) : Array(FieldInfo)
      fields = [] of FieldInfo
      params = Noir::TreeSitter.field(decl, "parameters")
      return fields unless params
      Noir::TreeSitter.each_named_child(params) do |component|
        declaration = parameter_declaration(component, source) || next
        name, type_name = declaration
        next if name.empty?
        info = dto_modifiers(component, source)
        fields << FieldInfo.new(name, "public", true, "", info.json_name, type_name, info.unwrap, info.ignored? || info.read_only?, record_component: true)
      end
      fields
    end

    # Decode a declaration once, even when it has several declarators.
    # A nil Lombok setter flag inherits the enclosing class default.
    private struct DtoModifiers
      property access = ""
      property? static = false
      property? final = false
      property? transient = false
      property setter : Bool?
      property? explicit = false
      property? ignored = false
      property? read_only = false
      property json_name : String?
      property unwrap : {String?, String?}?

      def generates_setter?(default : Bool) : Bool
        return false if final?
        @setter.nil? ? default : !!@setter
      end
    end

    private def dto_modifiers(decl : LibTreeSitter::TSNode, source : String) : DtoModifiers
      info = DtoModifiers.new
      mods = Noir::TreeSitter.first_named_child(decl)
      return info unless mods && Noir::TreeSitter.node_type(mods) == "modifiers"

      LibTreeSitter.ts_node_child_count(mods).times do |i|
        child = LibTreeSitter.ts_node_child(mods, i.to_u32)
        case kind = Noir::TreeSitter.node_type(child)
        when "public", "private", "protected"
          info.access = kind
        when "static"
          info.static = true
        when "final"
          info.final = true
        when "transient"
          info.transient = true
        when "annotation", "marker_annotation"
          next unless name = Noir::TreeSitter.field(child, "name")
          case simple_name(Noir::TreeSitter.node_text(name, source))
          when "Setter"
            info.setter = public_setter?(child, source)
          when "JsonSetter"
            info.explicit = true
            info.json_name = annotation_string_arg(child, source).presence || info.json_name
          when "JsonProperty"
            info.explicit = true
            info.json_name ||= annotation_string_arg(child, source).presence
            if access = annotation_value(child, source, "access")
              info.read_only = enum_constant(access, source) == "READ_ONLY"
            end
          when "JsonIgnore"
            info.ignored = !annotation_value(child, source).try { |value| Noir::TreeSitter.node_type(value) == "false" }
          when "JsonUnwrapped"
            info.unwrap = json_unwrap(child, source)
          end
        end
      end
      info
    end

    private def enum_constant(value : LibTreeSitter::TSNode, source : String) : String
      name = Noir::TreeSitter.field(value, "field") || value
      Noir::TreeSitter.node_text(name, source)
    end

    # Only the selected argument counts. A comment, wire name or default
    # value may contain text that looks like another option.
    private def annotation_value(ann : LibTreeSitter::TSNode, source : String, key : String = "value") : LibTreeSitter::TSNode?
      return unless args = Noir::TreeSitter.field(ann, "arguments")
      Noir::TreeSitter.each_named_child(args) do |arg|
        case Noir::TreeSitter.node_type(arg)
        when "element_value_pair"
          next unless name = Noir::TreeSitter.field(arg, "key")
          return Noir::TreeSitter.field(arg, "value") if Noir::TreeSitter.node_text(name, source) == key
        when "line_comment", "block_comment"
          next
        else
          return arg if key == "value"
        end
      end
      nil
    end

    # `{prefix, suffix}` of a `@JsonUnwrapped` field or record component
    # (both "" by default, nil when not a string literal); nil when absent
    # or `enabled = false`.
    private def json_unwrap(ann : LibTreeSitter::TSNode, source : String) : {String?, String?}?
      prefix : String? = ""
      suffix : String? = ""
      if args = Noir::TreeSitter.field(ann, "arguments")
        Noir::TreeSitter.each_named_child(args) do |arg|
          next unless Noir::TreeSitter.node_type(arg) == "element_value_pair"
          key = Noir::TreeSitter.field(arg, "key").try { |node| Noir::TreeSitter.node_text(node, source) }
          val = Noir::TreeSitter.field(arg, "value")
          next unless key && val
          return if key == "enabled" && Noir::TreeSitter.node_text(val, source) == "false"
          literal = decode_string_literal(val, source) if Noir::TreeSitter.node_type(val) == "string_literal"
          prefix = literal if key == "prefix"
          suffix = literal if key == "suffix"
        end
      end
      {prefix, suffix}
    end

    # Simple names of the `@interface` types declared in `source` that are
    # meta-annotated with an injected-argument annotation
    # (`@AuthenticationPrincipal public @interface CurrentMember {}`).
    # Spring resolves such a parameter annotation like the one it carries,
    # so callers pass these back as `injected_annotations`.
    def extract_injected_annotation_types_from(root : LibTreeSitter::TSNode, source : String) : Array(String)
      names = [] of String
      Noir::TreeSitter.walk(root) do |node|
        next unless Noir::TreeSitter.node_type(node) == "annotation_type_declaration"
        next unless name_node = Noir::TreeSitter.field(node, "name")
        each_annotation_on(node, source) do |ann|
          if INJECTED_PARAM_ANNOTATIONS.includes?(ann)
            names << Noir::TreeSitter.node_text(name_node, source)
            break
          end
        end
      end
      names
    end

    # Map each `class` to the simple name of its superclass
    # (`{"Owner" => "Person"}` for `class Owner extends Person`). Drives
    # cross-file DTO inheritance: a command object that extends a base
    # entity binds the parent's fields too, so the index merges them in
    # via `TreeSitterJavaDtoIndex`. Interfaces are skipped — only the
    # single `extends` superclass carries bindable fields.
    def extract_class_supertypes_from(root : LibTreeSitter::TSNode, source : String) : Hash(String, String)
      results = Hash(String, String).new
      walk_dto_types(root) do |decl|
        next unless Noir::TreeSitter.node_type(decl) == "class_declaration"
        name_node = Noir::TreeSitter.field(decl, "name")
        next unless name_node
        super_node = Noir::TreeSitter.field(decl, "superclass")
        next unless super_node
        super_name = simple_superclass_name(Noir::TreeSitter.node_text(super_node, source))
        next if super_name.empty?
        type_keys(decl, Noir::TreeSitter.node_text(name_node, source), source).each { |key| results[key] = super_name }
      end
      results
    end

    TYPE_DECLARATIONS = Set{"class_declaration", "interface_declaration", "enum_declaration", "record_declaration", "annotation_type_declaration"}

    # Index keys for a type: its simple name, plus `Outer.Inner` when it is
    # nested, the name a parameter written `Outer.Inner` resolves to.
    private def type_keys(decl : LibTreeSitter::TSNode, name : String, source : String) : Array(String)
      qualified = name
      node = decl
      while node = Noir::TreeSitter.parent(node)
        next unless TYPE_DECLARATIONS.includes?(Noir::TreeSitter.node_type(node))
        next unless outer = Noir::TreeSitter.field(node, "name")
        qualified = "#{Noir::TreeSitter.node_text(outer, source)}.#{qualified}"
      end
      qualified == name ? [name] : [name, qualified]
    end

    # The DTO index key a written type resolves to: the longest dotted
    # suffix the index knows (`com.ex.OrderDto.Request` -> `OrderDto.Request`
    # -> `Request`). `qualified_only` never falls back to the bare simple
    # name of a dotted type, so `org.example.Model` does not bind a project
    # `Model`.
    private def dto_key(class_fields : Hash(String, Array(FieldInfo)), type_name : String, qualified_only = false) : String?
      key = type_name.strip
      # A qualified wildcard bound or an unhandled wrapper is not a
      # concrete type. Suffix lookup would otherwise drop the bound.
      return if key.starts_with?('?') || key.includes?('<') || key.ends_with?(']')
      return key if class_fields.has_key?(key)
      while dot = key.byte_index('.')
        key = key.byte_slice(dot + 1)
        break if qualified_only && !key.includes?('.')
        return key if class_fields.has_key?(key)
      end
      nil
    end

    # `extends com.example.Base<T>` -> `Base`. The tree-sitter
    # `superclass` node text carries the `extends` keyword, an optional
    # package qualifier, and optional generic arguments — strip all
    # three down to the simple type name the field index is keyed on.
    private def simple_superclass_name(text : String) : String
      name = text.strip
      name = name.lchop("extends").strip if name.starts_with?("extends")
      name = name.split('<', 2).first
      name = name.split('.').last
      name.strip
    end

    # Extract parameters for `method_name` on `class_name`. Returns
    # `[]` when the method isn't found. `parameter_format` is the
    # method's default-shape hint (e.g. "form" when `@PostMapping` +
    # no explicit `consumes`); individual parameter annotations
    # override it.
    #
    # `class_fields` is the pre-built DTO index — a parameter whose
    # type matches a key is expanded into one `Param` per public /
    # setter-backed field on that class.
    def extract_method_parameters_from(root : LibTreeSitter::TSNode,
                                       source : String,
                                       class_name : String,
                                       method_name : String,
                                       verb : String,
                                       parameter_format : String?,
                                       class_fields : Hash(String, Array(FieldInfo)),
                                       target_line : Int32? = nil,
                                       constants : Hash(String, String)? = nil,
                                       index : FileIndex? = nil,
                                       injected_annotations : Set(String)? = nil,
                                       converted_types : Set(String)? = nil,
                                       disallowed_fields : Array(String)? = nil,
                                       injected_types : Set(String)? = nil,
                                       binders : Array(BinderRule)? = nil) : Array(Param)
      index ||= build_file_index(root, source)
      method = find_method(index, class_name, method_name, target_line)
      return [] of Param unless method
      # `constants` is file-scoped and identical for every route in a
      # file. Callers that emit many routes per file (spring.cr) build it
      # once and pass it in; the nil default keeps every other analyzer's
      # call site working by recomputing it here.
      resolved_constants = constants || TreeSitterJavaRouteExtractor.extract_string_constants_from(root, source)
      # Single-file callers may have no project advice index. Keep the
      # parsed local rules alongside the method lookup in that case.
      binders ||= index.local_binders ||= binder_rules_from(root, source, resolved_constants)
      if disallowed_fields && !disallowed_fields.empty?
        denied = FieldPatterns.new(disallowed_fields.map(&.downcase))
        binders = binders + [BinderRule.new(class_name, nil, [] of String, denied: denied)]
      end
      model_attributes = index.suppliers[class_name] ||= model_attribute_suppliers(root, source, class_name)
      collect_method_params(method, source, verb, parameter_format, class_fields, resolved_constants, class_name, model_attributes,
        injected_annotations || Set(String).new, converted_types || Set(String).new, binders,
        injected_types || Set(String).new)
    end

    # Per-file memo for callers that look up many routes in one parsed
    # file (spring.cr). Without it every route re-walked the whole tree
    # to find its method and re-scanned every method of its class for
    # `@ModelAttribute` suppliers: quadratic in a controller's size.
    class FileIndex
      # "Class#method" -> every same-named method, in tree order.
      getter methods = Hash(String, Array(LibTreeSitter::TSNode)).new { |hash, key| hash[key] = [] of LibTreeSitter::TSNode }
      getter suppliers = Hash(String, Array(ModelAttributeSupplier)).new
      property local_binders : Array(BinderRule)?
    end

    def build_file_index(root : LibTreeSitter::TSNode, source : String) : FileIndex
      index = FileIndex.new
      walk_class_containers(root) do |decl|
        name_node = Noir::TreeSitter.field(decl, "name")
        body = Noir::TreeSitter.field(decl, "body")
        next unless name_node && body
        class_name = Noir::TreeSitter.node_text(name_node, source)
        Noir::TreeSitter.each_named_child(body) do |member|
          next unless Noir::TreeSitter.node_type(member) == "method_declaration"
          next unless mn = Noir::TreeSitter.field(member, "name")
          index.methods["#{class_name}##{Noir::TreeSitter.node_text(mn, source)}"] << member
        end
      end
      index
    end

    # Find `@*Mapping` annotation on (class_name, method_name) and
    # read its `consumes = ...` attribute. Returns "form" / "json" /
    # nil — matches `spring.cr`'s legacy helper semantics so the
    # analyzer can swap this in without behaviour drift.
    def extract_consumes_from(root : LibTreeSitter::TSNode, source : String, class_name : String, method_name : String,
                              index : FileIndex? = nil) : String?
      method = find_method(index || build_file_index(root, source), class_name, method_name)
      return unless method
      ann = mapping_annotation_on(method, source)
      return unless ann
      args = Noir::TreeSitter.field(ann, "arguments")
      return unless args
      result : String? = nil
      Noir::TreeSitter.each_named_child(args) do |arg|
        next unless Noir::TreeSitter.node_type(arg) == "element_value_pair"
        key = Noir::TreeSitter.field(arg, "key")
        val = Noir::TreeSitter.field(arg, "value")
        next unless key && val
        next unless Noir::TreeSitter.node_text(key, source) == "consumes"
        text = Noir::TreeSitter.node_text(val, source)
        if text.ends_with?("APPLICATION_FORM_URLENCODED_VALUE")
          result = "form"
        elsif text.ends_with?("APPLICATION_JSON_VALUE")
          result = "json"
        end
      end
      result
    end

    # Return the file's `package com.foo.bar;` declaration as a
    # dotted name, or `""` when no package declaration is present.
    def extract_package_name(source : String) : String
      result = ""
      Noir::TreeSitter.parse_java(source) do |root|
        result = extract_package_name_from(root, source)
      end
      result
    end

    def extract_package_name_from(root : LibTreeSitter::TSNode, source : String) : String
      Noir::TreeSitter.each_named_child(root) do |node|
        next unless Noir::TreeSitter.node_type(node) == "package_declaration"
        Noir::TreeSitter.each_named_child(node) do |child|
          ty = Noir::TreeSitter.node_type(child)
          if ty == "scoped_identifier" || ty == "identifier"
            return Noir::TreeSitter.node_text(child, source)
          end
        end
      end
      ""
    end

    # Return every `import` in the source as `ImportDecl`. Static imports
    # (`import static ...`) are skipped since they don't contribute DTO
    # classes.
    def extract_imports(source : String) : Array(ImportDecl)
      results = [] of ImportDecl
      Noir::TreeSitter.parse_java(source) do |root|
        results = extract_imports_from(root, source)
      end
      results
    end

    def extract_imports_from(root : LibTreeSitter::TSNode, source : String) : Array(ImportDecl)
      results = [] of ImportDecl
      Noir::TreeSitter.each_named_child(root) do |node|
        next unless Noir::TreeSitter.node_type(node) == "import_declaration"
        # Static imports emit `(static)` as a child; skip them.
        text = Noir::TreeSitter.node_text(node, source)
        next if text.starts_with?("import static")

        path = ""
        wildcard = false
        Noir::TreeSitter.each_named_child(node) do |child|
          case Noir::TreeSitter.node_type(child)
          when "scoped_identifier", "identifier"
            path = Noir::TreeSitter.node_text(child, source) if path.empty?
          when "asterisk"
            wildcard = true
          end
        end
        results << ImportDecl.new(path, wildcard) unless path.empty?
      end
      results
    end

    # Return the set of class/interface simple names annotated with
    # `@FeignClient` in `source`. Spring Cloud Feign interfaces are
    # treated as remote clients in the analyzer's output.
    def extract_feign_client_classes_from(root : LibTreeSitter::TSNode, source : String) : Set(String)
      result = Set(String).new
      walk_class_containers(root) do |decl|
        name_node = Noir::TreeSitter.field(decl, "name")
        next unless name_node
        each_annotation_on(decl, source) do |ann_name|
          if ann_name == "FeignClient"
            result << Noir::TreeSitter.node_text(name_node, source)
            break
          end
        end
      end
      result
    end

    # Return the set of class/interface simple names that declare a
    # Spring HTTP Interface. These are remote client contracts when used
    # with HttpServiceProxyFactory, so Spring analyzer output marks them
    # internal like Feign clients.
    def extract_http_exchange_client_classes_from(root : LibTreeSitter::TSNode, source : String) : Set(String)
      result = Set(String).new
      walk_class_containers(root) do |decl|
        next unless Noir::TreeSitter.node_type(decl) == "interface_declaration"
        name_node = Noir::TreeSitter.field(decl, "name")
        next unless name_node

        if http_exchange_interface?(decl, source)
          result << Noir::TreeSitter.node_text(name_node, source)
        end
      end
      result
    end

    # ---- private helpers ----------------------------------------------

    # Walk every class/interface/record declaration in the tree.
    private def walk_class_containers(node : LibTreeSitter::TSNode, &block : LibTreeSitter::TSNode ->)
      ty = Noir::TreeSitter.node_type(node)
      if ty == "class_declaration" || ty == "interface_declaration" || ty == "record_declaration"
        block.call(node)
      end
      Noir::TreeSitter.each_named_child(node) do |child|
        walk_class_containers(child, &block)
      end
    end

    private def http_exchange_interface?(decl : LibTreeSitter::TSNode, source : String) : Bool
      each_annotation_on(decl, source) do |ann_name|
        return true if ann_name == "HttpExchange"
      end

      return false unless body = Noir::TreeSitter.field(decl, "body")
      Noir::TreeSitter.each_named_child(body) do |member|
        next unless Noir::TreeSitter.node_type(member) == "method_declaration"
        each_annotation_on(member, source) do |ann_name|
          return true if ann_name == "HttpExchange" || ann_name.ends_with?("Exchange")
        end
      end

      false
    end

    # Find the (class_name, method_name) method_declaration in the
    # tree. Returns nil when absent.
    # Locate the `method_declaration` named `method_name` inside class
    # `class_name`. When `target_line` is given (the route's mapping
    # annotation row, 0-based) it disambiguates overloaded handlers: the
    # annotation sits inside the *correct* overload's node span, so the
    # method whose `[start_row, end_row]` range contains `target_line`
    # wins. Without a line hint — or when no overload contains it — the
    # first same-named method is returned, preserving prior behaviour.
    private def find_method(index : FileIndex,
                            class_name : String,
                            method_name : String,
                            target_line : Int32? = nil) : LibTreeSitter::TSNode?
      candidates = index.methods["#{class_name}##{method_name}"]?
      return unless candidates
      if line = target_line
        candidates.each do |member|
          return member if line >= Noir::TreeSitter.node_start_row(member) && line <= Noir::TreeSitter.node_end_row(member)
        end
      end
      candidates.first
    end

    private def find_class(root : LibTreeSitter::TSNode,
                           source : String,
                           class_name : String) : LibTreeSitter::TSNode?
      result : LibTreeSitter::TSNode? = nil
      walk_class_containers(root) do |decl|
        next if result
        name_node = Noir::TreeSitter.field(decl, "name")
        next unless name_node
        result = decl if Noir::TreeSitter.node_text(name_node, source) == class_name
      end
      result
    end

    private def model_attribute_suppliers(root : LibTreeSitter::TSNode,
                                          source : String,
                                          class_name : String) : Array(ModelAttributeSupplier)
      suppliers = [] of ModelAttributeSupplier
      class_decl = find_class(root, source, class_name)
      return suppliers unless class_decl
      body = Noir::TreeSitter.field(class_decl, "body")
      return suppliers unless body

      Noir::TreeSitter.each_named_child(body) do |member|
        next unless Noir::TreeSitter.node_type(member) == "method_declaration"
        ann = annotation_node_on(member, source, "ModelAttribute")
        next unless ann

        return_type = method_return_type(member, source)
        unless return_type.empty? || return_type == "void"
          attr_name = annotation_string_arg(ann, source) || default_model_attribute_name(return_type)
          if path_only_model_attribute_supplier?(member, source)
            suppliers << ModelAttributeSupplier.new(attr_name, simple_type_name(return_type))
          end
        end

        suppliers.concat(model_put_suppliers(member, source))
      end

      suppliers.uniq { |supplier| {supplier.name, supplier.type_name} }
    end

    private def model_put_suppliers(method : LibTreeSitter::TSNode,
                                    source : String) : Array(ModelAttributeSupplier)
      suppliers = [] of ModelAttributeSupplier
      text = Noir::TreeSitter.node_text(method, source)
      declarations = Hash(String, String).new

      text.scan(/\b([A-Z][A-Za-z0-9_.$]*(?:\s*<[^;=()]*>)?)\s+([a-z][A-Za-z0-9_]*)\s*=/m) do |match|
        declarations[match[2]] = simple_type_name(match[1])
      end

      text.scan(/\b[A-Za-z_][A-Za-z0-9_]*\.put\(\s*"([^"]+)"\s*,\s*([A-Za-z_][A-Za-z0-9_]*)\s*\)/m) do |match|
        attr_name = match[1]
        var_name = match[2]
        if type_name = declarations[var_name]?
          suppliers << ModelAttributeSupplier.new(attr_name, type_name)
        end
      end

      suppliers
    end

    private def path_only_model_attribute_supplier?(method : LibTreeSitter::TSNode, source : String) : Bool
      params = Noir::TreeSitter.field(method, "parameters")
      return false unless params

      saw_path_variable = false
      Noir::TreeSitter.each_named_child(params) do |param|
        next unless Noir::TreeSitter.node_type(param) == "formal_parameter"
        next if framework_model_output_param?(param, source)

        ann = annotation_node_on(param, source, "PathVariable")
        return false unless ann
        return false if annotation_text(ann, source).includes?("required = false") ||
                        annotation_text(ann, source).includes?("required=false")
        saw_path_variable = true
      end

      saw_path_variable
    end

    private def framework_model_output_param?(param : LibTreeSitter::TSNode, source : String) : Bool
      type_node = Noir::TreeSitter.field(param, "type")
      return false unless type_node

      type_name = simple_type_name(Noir::TreeSitter.node_text(type_node, source)).downcase
      type_name == "map" || type_name == "model" || type_name == "modelmap"
    end

    private def method_return_type(method : LibTreeSitter::TSNode, source : String) : String
      if type_node = Noir::TreeSitter.field(method, "type")
        return simple_type_name(Noir::TreeSitter.node_text(type_node, source))
      end

      ""
    end

    private def annotation_node_on(decl : LibTreeSitter::TSNode,
                                   source : String,
                                   annotation_name : String) : LibTreeSitter::TSNode?
      mods = find_modifiers(decl)
      return unless mods
      Noir::TreeSitter.each_named_child(mods) do |ann|
        ty = Noir::TreeSitter.node_type(ann)
        next unless ty == "annotation" || ty == "marker_annotation"
        n = Noir::TreeSitter.field(ann, "name")
        next unless n
        return ann if simple_name(Noir::TreeSitter.node_text(n, source)) == annotation_name
      end
      nil
    end

    private def annotation_string_arg(ann : LibTreeSitter::TSNode, source : String) : String?
      args = Noir::TreeSitter.field(ann, "arguments")
      return unless args

      Noir::TreeSitter.each_named_child(args) do |arg|
        case Noir::TreeSitter.node_type(arg)
        when "string_literal"
          return decode_string_literal(arg, source)
        when "element_value_pair"
          key = Noir::TreeSitter.field(arg, "key")
          val = Noir::TreeSitter.field(arg, "value")
          next unless key && val
          next unless Noir::TreeSitter.node_text(key, source) == "value" ||
                      Noir::TreeSitter.node_text(key, source) == "name"
          return decode_string_literal(val, source) if Noir::TreeSitter.node_type(val) == "string_literal"
        end
      end
      nil
    end

    private def annotation_text(ann : LibTreeSitter::TSNode, source : String) : String
      Noir::TreeSitter.node_text(ann, source)
    end

    private def default_model_attribute_name(type_name : String) : String
      simple = simple_type_name(type_name)
      return "" if simple.empty?

      return simple if simple.size > 1 && simple[0].uppercase? && simple[1].uppercase?
      simple[0].downcase.to_s + simple[1..]
    end

    private def simple_type_name(type_name : String) : String
      name = type_name.strip
      name = name.sub(/\A(?:public|protected|private|static|final|abstract)\s+/, "") if name.each_char.any?(&.ascii_whitespace?)
      if idx = name.index('<')
        name = name[...idx]
      end
      name = name.gsub(/\[\s*\]/, "") if name.includes?('[')
      if idx = name.rindex('.')
        name = name[(idx + 1)..]
      end
      name.strip
    end

    # Iterate annotation names (marker or full) attached to a
    # declaration's `modifiers` child. Yields just the simple name
    # (e.g. `"RequestParam"` even for `@org.springframework.web.bind.
    # annotation.RequestParam`).
    private def each_annotation_on(decl : LibTreeSitter::TSNode, source : String, &)
      mods = find_modifiers(decl)
      return unless mods
      Noir::TreeSitter.each_named_child(mods) do |ann|
        ty = Noir::TreeSitter.node_type(ann)
        next unless ty == "annotation" || ty == "marker_annotation"
        n = Noir::TreeSitter.field(ann, "name")
        next unless n
        yield simple_name(Noir::TreeSitter.node_text(n, source))
      end
    end

    private def simple_name(full : String) : String
      if idx = full.rindex('.')
        full[(idx + 1)..]
      else
        full
      end
    end

    # Find the first annotation whose simple name ends with "Mapping".
    private def mapping_annotation_on(decl : LibTreeSitter::TSNode, source : String) : LibTreeSitter::TSNode?
      mods = find_modifiers(decl)
      return unless mods
      Noir::TreeSitter.each_named_child(mods) do |ann|
        ty = Noir::TreeSitter.node_type(ann)
        next unless ty == "annotation" || ty == "marker_annotation"
        n = Noir::TreeSitter.field(ann, "name")
        next unless n
        return ann if simple_name(Noir::TreeSitter.node_text(n, source)).ends_with?("Mapping")
      end
      nil
    end

    # ---- class field introspection ------------------------------------

    private def collect_class_fields(body : LibTreeSitter::TSNode,
                                     source : String,
                                     constructor : Bool = false,
                                     bean_setters : Bool = false) : Array(FieldInfo)
      declared = [] of Tuple(String, String, String, DtoModifiers) # name, type, initializer, modifiers
      setter_targets = Set(String).new
      static_setters = Set(String).new
      # Jackson drops a property any accessor `@JsonIgnore`s, unless another
      # one names it with `@JsonProperty` (the write-only password idiom:
      # `@JsonIgnore` getter, `@JsonProperty` setter).
      json_ignored = Set(String).new
      json_kept = Set(String).new
      read_only = Set(String).new
      # `@JsonProperty("hh") setH(..)`: the accessor names the property's key.
      renamed = Hash(String, String).new

      Noir::TreeSitter.each_named_child(body) do |member|
        case Noir::TreeSitter.node_type(member)
        when "field_declaration"
          # Static fields are class constants (`serialVersionUID`,
          # `public static final` config keys), never instance state a
          # request body populates — skip them. This also keeps Lombok
          # `@Data` from promoting constants to params, since Lombok
          # never synthesises accessors for static fields.
          info = dto_modifiers(member, source)
          next if info.static?
          type_name = Noir::TreeSitter.field(member, "type").try { |node| binding_type(node, source) } || ""
          Noir::TreeSitter.each_named_child(member) do |dec|
            next unless Noir::TreeSitter.node_type(dec) == "variable_declarator"
            next unless name_node = Noir::TreeSitter.field(dec, "name")
            name = Noir::TreeSitter.node_text(name_node, source)
            init = Noir::TreeSitter.field(dec, "value").try { |value| Noir::TreeSitter.node_text(value, source) } || ""
            field_type = declarator_type(dec, type_name)
            declared << {name, field_type, init, info}
          end
        when "method_declaration"
          mn = Noir::TreeSitter.field(member, "name")
          next unless mn
          name = Noir::TreeSitter.node_text(mn, source)
          info = dto_modifiers(member, source)
          setter = name.starts_with?("set")
          property = bean_property(name)
          next unless property || info.explicit?
          is_getter = property && !setter
          next unless accessor_arity(member) == (is_getter ? 0 : 1)
          # Spring BeanWrapper accepts public static setters. Jackson
          # ignores static accessors, including their annotations.
          if info.static?
            static_setters << property if property && setter && info.access == "public"
            next
          end
          next if is_getter && !valid_getter?(member, source, name)
          if property
            json_ignored << property if info.ignored?
            read_only << property if info.read_only?
            setter_targets << property if setter && info.access == "public"
          end
          # An explicitly named setter can bind a separately ignored field.
          if info.explicit? && !info.read_only? && !info.ignored?
            json_kept << property if property
            if named = info.json_name
              json_kept << named
              renamed[property] ||= named if property
            end
          end
        end
      end

      declared.map do |field_name, type_name, init, info|
        generated = !constructor && info.generates_setter?(bean_setters)
        json_name = info.json_name
        # Lombok and bean accessors for a primitive `boolean isFoo` are
        # `isFoo()` / `setFoo()`, so Jackson and `WebDataBinder` both bind
        # the property `foo`. A `Boolean isFoo` gets `setIsFoo()` and keeps
        # its name; `@JsonProperty` on the field names the key itself. An
        # acronym (`isURL`) keeps its name too: `Introspector` would not
        # lowercase `URL`, while Jackson would.
        name = field_name
        if !json_name && type_name == "boolean" && field_name.matches?(/\Ais[A-Z](?![A-Z])/) && !setter_targets.includes?(field_name)
          property = field_name[2].downcase.to_s + field_name[3..]
          name = property if generated || setter_targets.includes?(property)
        end
        has_setter = (constructor && init.empty?) || generated || setter_targets.includes?(name)
        json_name ||= renamed[name]?
        kept = (info.explicit? && !info.ignored?) || json_kept.includes?(name) || (json_name && json_kept.includes?(json_name))
        ignored = info.read_only? || read_only.includes?(name)
        ignored ||= (info.ignored? || json_ignored.includes?(name)) && !kept
        ignored ||= info.transient? && !has_setter && !kept
        FieldInfo.new(name, info.access, has_setter || static_setters.includes?(name), init, json_name, type_name, info.unwrap, ignored, field_name)
      end
    end

    # Annotations can contain arbitrarily nested argument lists and
    # strings with Java punctuation. Drop complete syntax nodes only.
    private def binding_type(node : LibTreeSitter::TSNode, source : String) : String
      raw = Noir::TreeSitter.node_text(node, source)
      if raw.includes?('@') || raw.includes?('/')
        raw = without_type_annotations(node, source)
      end
      # Java permits whitespace around dots and array brackets.
      if (raw.includes?('.') || raw.includes?('[')) && raw.matches?(/\s/)
        raw = raw.gsub(/\s+/, " ").gsub(/ ?([.\[\]]) ?/, "\\1")
      end
      raw
    end

    private def without_type_annotations(node : LibTreeSitter::TSNode, source : String) : String
      start = LibTreeSitter.ts_node_start_byte(node).to_i
      String.build do |io|
        Noir::TreeSitter.walk(node) do |child|
          pos = LibTreeSitter.ts_node_start_byte(child).to_i
          next if pos < start
          case Noir::TreeSitter.node_type(child)
          when "annotation", "marker_annotation", "block_comment", "line_comment"
            io << source.byte_slice(start, pos - start) << ' '
            start = LibTreeSitter.ts_node_end_byte(child).to_i
          end
        end
        io << source.byte_slice(start, LibTreeSitter.ts_node_end_byte(node).to_i - start)
      end.strip
    end

    # Dimensions after the identifier belong only to that declarator.
    private def declarator_type(dec : LibTreeSitter::TSNode, type_name : String) : String
      dimensions = Noir::TreeSitter.field(dec, "dimensions") || return type_name
      rank = 0
      LibTreeSitter.ts_node_child_count(dimensions).times do |i|
        child = LibTreeSitter.ts_node_child(dimensions, i.to_u32)
        rank += 1 if Noir::TreeSitter.node_type(child) == "["
      end
      type_name + "[]" * rank
    end

    # JavaBeans Introspector.decapitalize preserves leading acronyms.
    private def bean_property(name : String) : String?
      suffix = name.lchop?("set") || name.lchop?("get") || name.lchop?("is")
      return if suffix.nil? || suffix.empty?
      return suffix if !suffix[0].uppercase? || (suffix.size > 1 && suffix[1].uppercase?)
      suffix[0].downcase.to_s + suffix[1..]
    end

    private def accessor_arity(member : LibTreeSitter::TSNode) : Int32
      arity = 0
      if parameters = Noir::TreeSitter.field(member, "parameters")
        Noir::TreeSitter.each_named_child(parameters) do |param|
          case Noir::TreeSitter.node_type(param)
          when "formal_parameter", "spread_parameter"
            arity += 1
          end
        end
      end
      arity
    end

    private def valid_getter?(member : LibTreeSitter::TSNode, source : String, name : String) : Bool
      type = Noir::TreeSitter.field(member, "type") || return false
      return_type = Noir::TreeSitter.node_text(type, source)
      return false if return_type == "void"
      !name.starts_with?("is") || {"boolean", "Boolean", "java.lang.Boolean"}.includes?(return_type)
    end

    private def public_setter?(ann : LibTreeSitter::TSNode, source : String) : Bool
      level = annotation_value(ann, source) || return true
      enum_constant(level, source) == "PUBLIC"
    end

    # ---- method parameter walk ----------------------------------------

    private def collect_method_params(method : LibTreeSitter::TSNode,
                                      source : String,
                                      verb : String,
                                      parameter_format : String?,
                                      class_fields : Hash(String, Array(FieldInfo)),
                                      constants : Hash(String, String),
                                      current_class : String,
                                      model_attributes = [] of ModelAttributeSupplier,
                                      injected_annotations = Set(String).new,
                                      converted_types = Set(String).new,
                                      binders : Array(BinderRule)? = nil,
                                      injected_types = Set(String).new) : Array(Param)
      params = [] of Param
      fparams = Noir::TreeSitter.field(method, "parameters")
      return params unless fparams

      # `current_format` carries over between parameters, matching the
      # legacy analyzer's sticky state: once a `@RequestParam` promotes
      # the format to "query", a subsequent un-annotated `String name`
      # argument is still emitted as a query parameter.
      current_format = parameter_format

      Noir::TreeSitter.each_named_child(fparams) do |fp|
        current_format = emit_param_for(fp, method, source, verb, current_format, parameter_format, class_fields, constants, current_class, params, model_attributes, injected_annotations, converted_types, binders, injected_types)
      end

      return params if params.size < 2

      # A JSON body and a form body cannot share one request: a value Spring
      # binds implicitly next to a JSON `@RequestBody` (`create(type: String,
      # @RequestBody req: Ev)`) can only arrive on the query string.
      if params.any? { |param| param.param_type == "json" }
        params.map! do |param|
          param.param_type = "query" if param.param_type == "form"
          param
        end
      end

      # Collapse duplicate `(name, type)` params. A handler binding two
      # command objects that share an inherited field — e.g. an `Owner`
      # and a `Pet` both extending a base entity with `id` — otherwise
      # surfaces `id` once per object, but the wire form carries a
      # single `id`. Distinct types (path `id` vs query `id`) are kept.
      seen = Set({String, String}).new
      params.select! { |param| seen.add?({param.name, param.param_type}) }
      params
    end

    private def emit_param_for(fp : LibTreeSitter::TSNode,
                               method : LibTreeSitter::TSNode,
                               source : String,
                               verb : String,
                               parameter_format : String?,
                               method_format : String?,
                               class_fields : Hash(String, Array(FieldInfo)),
                               constants : Hash(String, String),
                               current_class : String,
                               sink : Array(Param),
                               model_attributes = [] of ModelAttributeSupplier,
                               injected_annotations = Set(String).new,
                               converted_types = Set(String).new,
                               binders : Array(BinderRule)? = nil,
                               injected_types = Set(String).new) : String?
      declaration = parameter_declaration(fp, source) || return parameter_format
      arg_name, type_name = declaration
      type_name = declarator_type(fp, type_name)

      # Annotation dispatch. A parameter may carry at most one of
      # `@PathVariable` / `@RequestBody` / `@RequestParam` /
      # `@RequestHeader` / `@CookieValue`; the first we see wins.
      ann_kind = nil
      ann_node : LibTreeSitter::TSNode? = nil
      nullable = false
      injected_param = false
      validated_param = false
      binding_disabled = false
      model_attribute = false
      model_attribute_name : String? = nil
      unknown_attribute = false
      pageable_default : LibTreeSitter::TSNode? = nil
      qualifier : LibTreeSitter::TSNode? = nil
      if mods = find_modifiers(fp)
        Noir::TreeSitter.each_named_child(mods) do |ann|
          ty = Noir::TreeSitter.node_type(ann)
          next unless ty == "annotation" || ty == "marker_annotation"
          n = Noir::TreeSitter.field(ann, "name")
          next unless n
          sn = simple_name(Noir::TreeSitter.node_text(n, source))
          nullable = true if sn == "Nullable"
          next if ann_kind
          injected_param = true if INJECTED_PARAM_ANNOTATIONS.includes?(sn) || injected_annotations.includes?(sn)
          validated_param = true if sn == "Valid" || sn == "Validated"
          if sn == "ModelAttribute"
            model_attribute = true
            each_binding_argument(ann, source) do |attr, val|
              case attr
              when "value", "name"
                model_attribute_name = resolve_annotation_string_value(val, source, constants, current_class)
                unknown_attribute = model_attribute_name.nil?
              when "binding"
                binding_disabled = binding_boolean(val, source) == false
              end
            end
          end
          pageable_default = ann if sn == "PageableDefault"
          qualifier = ann if sn == "Qualifier"
          case sn
          when "PathVariable"
            ann_kind = :path
            ann_node = ann
          when "RequestBody"
            ann_kind = :body
            ann_node = ann
          when "RequestParam"
            ann_kind = :query
            ann_node = ann
          when "RequestHeader"
            ann_kind = :header
            ann_node = ann
          when "CookieValue"
            ann_kind = :cookie
            ann_node = ann
          when "RequestPart"
            # One multipart part: a file, or a value (usually JSON) a
            # message converter reads whole. Either way it is one body
            # input named after the part, never the DTO's fields.
            ann_kind = :part
            ann_node = ann
          end
        end
      end

      return parameter_format if ann_kind == :path # legacy: @PathVariable is not emitted
      # `HttpEntity<T>` / `RequestEntity<T>` hand the handler the body as T.
      ann_kind = :body if ann_kind.nil? && type_name.includes?('<') && type_name.matches?(ENTITY_BODY_TYPE) && !class_fields.has_key?(simple_type_name(type_name))

      # An argument-resolver parameter (`@AuthenticationPrincipal`, …) with
      # no request-binding annotation is server-supplied, not a request
      # input — drop it before the implicit-binding path can expand its
      # (often DTO-typed) fields into phantom params.
      return parameter_format if ann_kind.nil? && injected_param
      # A resolver keyed on the parameter's type supplies it too, unless
      # `@ModelAttribute`, whose resolver runs first, claims it.
      return parameter_format if ann_kind.nil? && !model_attribute && !injected_types.empty? && injected_types.includes?(simple_type_name(type_name))
      if ann_kind.nil? && !validated_param &&
         supplied_model_attribute_param?(arg_name, type_name, model_attribute_name, model_attributes)
        return parameter_format
      end

      effective_format = parameter_format
      # A carried-over "json"/"header"/"cookie" format came from a
      # *previous* parameter's own annotation (`@RequestBody`,
      # `@RequestHeader`, `@CookieValue`) and describes how that
      # parameter was bound — it says nothing about how Spring binds
      # *this*, un-annotated one. Drop it here so the un-annotated
      # branch below recomputes the correct verb-based format ("form"
      # on POST, "query" otherwise) instead of mislabeling this
      # parameter with the previous one's transport. "query" is left
      # sticky on purpose: it already matches the implicit-binding
      # default and existing fixtures rely on the carry-over.
      #
      # A command object, `HttpServletRequest` or `Pageable` takes no part in
      # that carry-over at all: its location depends on the verb and the
      # method's `consumes`, not on which argument happens to precede it.
      unwrapped = unwrap_optional(type_name, class_fields)
      simple_param, multipart = parameter_kind(unwrapped, class_fields)
      if simple_param && ann_kind == :body && !class_fields.empty?
        simple_param = !class_fields.has_key?(collection_element_type(type_name, class_fields))
      end
      if ann_kind.nil? && !simple_param
        effective_format = method_format == "form" ? "form" : nil
      elsif ann_kind.nil? && (effective_format == "json" || effective_format == "header" || effective_format == "cookie")
        effective_format = nil
      end
      case ann_kind
      when :body
        # The body's media type comes from the method's `consumes`, never
        # from the carry-over of a preceding parameter's binding.
        effective_format = method_format || "json"
      when :query
        effective_format = "query"
      when :header
        effective_format = "header"
      when :cookie
        effective_format = "cookie"
      when :part
        effective_format = "form"
      end
      if effective_format.nil?
        # No parameter annotation and no `consumes` hint. Spring still
        # binds the argument implicitly:
        #   * a scalar (or array/collection of scalars) and a command
        #     object both bind from request values for every verb — query
        #     string on GET/DELETE/…, form body on POST;
        #   * a framework argument-resolver type (Model,
        #     HttpServletRequest, Pageable, Authentication, BindingResult,
        #     …) binds from neither and must not surface.
        # Emit only the first two kinds; recognise a command object by its
        # presence in the resolved DTO field map. POST keeps the legacy
        # "form" classification; other verbs use "query" (no implicit
        # request body). Applying this per-parameter — rather than
        # pre-seeding the whole method — lets an explicit `@RequestBody` on
        # the same POST resolve to "json" instead of being dragged along.
        bindable = simple_param || dto_key(class_fields, type_name, qualified_only: true) ||
                   SERVLET_REQUEST_TYPES.includes?(type_name) || pageable_type?(type_name)
        return parameter_format unless bindable
        effective_format = verb == "POST" ? "form" : "query"
      end
      # Format handed to the next argument; see the carry-over note above.
      carry_format = ann_kind == :body || ann_kind == :part || (ann_kind.nil? && !simple_param) ? parameter_format : effective_format
      # Spring gives a String the whole body. The argument name is never a wire key.
      if ann_kind == :body && simple_param && {"String", "java.lang.String"}.includes?(type_name)
        scan_string_body_keys(method, source, arg_name, sink) if effective_format == "json"
        return carry_format
      end

      return carry_format if binding_disabled && simple_param

      # A multipart file is a body part even when `@RequestParam` names it.
      effective_format = "form" if multipart

      wire_name, default_value, required = binding_options(ann_node, source, constants, current_class, ann_kind != :body)

      # Spring converts a named query map from a single value. A header
      # map always gathers every header, even when it specifies a name.
      map_binding = false
      if !simple_param && (ann_kind == :query || ann_kind == :header || ann_kind == :body)
        binding = ann_kind == :body ? type_name : unwrapped
        map_binding = !binding.ends_with?("[]") && MAP_LIKE_TYPES.includes?(simple_type_name(binding))
      end
      single_value = case ann_kind
                     when :part, :cookie then true
                     when :query         then !map_binding || (wire_name && !wire_name.blank?)
                     when :header        then !map_binding
                     else                     false
                     end
      if simple_param || single_value
        parameter_name = wire_name && !wire_name.empty? ? wire_name : arg_name
        param = Param.new(parameter_name, default_value || "", effective_format)
        param.schema = json_schema(type_name, class_fields)
        optional = ann_kind && (nullable || unwrapped != type_name || optional_type?(type_name, class_fields))
        param.required = default_value || optional ? false : required
        sink << param
      elsif SERVLET_REQUEST_TYPES.includes?(type_name)
        scan_accessor_calls(method, source, arg_name, {
          "getParameter"       => effective_format,
          "getParameterValues" => effective_format,
          "getHeader"          => "header",
          "getHeaders"         => "header",
          "getIntHeader"       => "header",
          "getDateHeader"      => "header",
        }, sink)
      elsif map_binding
        # A `@RequestParam Map` / `@RequestHeader HttpHeaders` / `@RequestBody
        # Map` holds every value; the ones the handler reads by literal key
        # are its inputs.
        # A form-encoded `@RequestBody MultiValueMap` is a form body; a
        # reassigned variable no longer holds the request's values.
        map_format = ann_kind == :body && simple_type_name(type_name).ends_with?("MultiValueMap") ? "form" : effective_format
        unless reassigned?(method, source, arg_name)
          scan_accessor_calls(method, source, arg_name, MAP_ACCESSORS.to_h { |accessor| {accessor, map_format} }, sink)
        end
      elsif ann_kind.nil? && pageable_type?(type_name)
        prefix = qualifier.try { |ann| annotation_value(ann, source) }.try { |val| resolve_annotation_string_value(val, source, constants, current_class) }
        defaults = pageable_defaults(pageable_default, source, constants, current_class)
        PAGEABLE_PARAMS.each_with_index do |name, i|
          key = prefix && !prefix.empty? ? "#{prefix}_#{name}" : name
          sink << Param.new(key, defaults[i], "query")
        end
      elsif ann_kind.nil? || ann_kind == :body
        return carry_format unless key = dto_key(class_fields, type_name) || dto_key(class_fields, collection_element_type(type_name, class_fields))
        fields = class_fields[key]
        # `@RequestBody` is deserialised by Jackson, which populates every
        # non-static instance field by reflection (and via
        # all-args/`@Builder` constructors) regardless of setter
        # visibility — so a Lombok `@Getter`-only or constructor-bound DTO
        # still binds all its fields. Form/model-attribute binding goes
        # through Spring's WebDataBinder. Direct field access also
        # includes private fields, using their declared names.
        json_body = effective_format == "json"
        schema_path = SchemaPath.new([key]) if json_body
        binding = json_body ? FormBinding.new : form_binding(binders, current_class, model_attribute_name, type_name, unknown_attribute)
        direct = binding.direct?
        binding_disabled ||= binding.disabled?
        fields.each do |field|
          # Constructor binding runs before Spring filters property values.
          filter_properties = !json_body && !field.record_component?
          next if filter_properties && binding_disabled
          next unless json_body || direct || field.access_modifier == "public" || field.has_setter?
          next if json_body && field.json_ignored?
          next if !json_body && paging_property?(field.type_name)
          # `WebDataBinder` binds a nested bean's properties by dotted path
          # (`pager.offset`), unless a registered `Formatter`/`Converter`
          # turns one value into it (`converted_types`). One level only;
          # JSON keeps the nested key.
          field_multipart = false
          nested = nil
          unless json_body
            scalar, field_multipart = parameter_kind(unwrap_optional(field.type_name, class_fields), class_fields)
            unless scalar || converted_types.includes?(field.type_name)
              nested = dto_key(class_fields, field.type_name, qualified_only: true).try { |nested_key| class_fields[nested_key] }
            end
          end
          if nested
            nested.each do |sub|
              next unless direct || sub.access_modifier == "public" || sub.has_setter?
              next if paging_property?(sub.type_name)
              path = direct ? "#{field.field_name}.#{sub.field_name}" : "#{field.name}.#{sub.name}"
              next if filter_properties && binding.excludes?(path)
              sink << Param.new(path, literal_default(sub), effective_format)
            end
          else
            property = direct ? field.field_name : field.name_for(effective_format)
            next if filter_properties && binding.excludes?(property)
            field_format = field_multipart ? "form" : effective_format
            param = Param.new(property, default_value || literal_default(field), field_format)
            param.schema = json_schema(field.type_name, class_fields, schema_path) if schema_path
            sink << param
          end
        end
      end

      carry_format
    end

    # A comment can precede a positional argument or appear between pairs.
    private def each_binding_argument(ann : LibTreeSitter::TSNode?, source : String, &)
      return unless ann && (args = Noir::TreeSitter.field(ann, "arguments"))
      Noir::TreeSitter.each_named_child(args) do |arg|
        case Noir::TreeSitter.node_type(arg)
        when "line_comment", "block_comment"
          next
        when "element_value_pair"
          key = Noir::TreeSitter.field(arg, "key") || next
          val = Noir::TreeSitter.field(arg, "value") || next
          yield Noir::TreeSitter.node_text(key, source), val
        else
          yield "value", arg
        end
      end
    end

    private NO_DEFAULT = {"ValueConstants.DEFAULT_NONE", "org.springframework.web.bind.annotation.ValueConstants.DEFAULT_NONE", "DEFAULT_NONE"}

    # A default (even "") overrides required=true. Keep unknown flags or
    # defaults unknown unless another option establishes optionality.
    private def binding_options(ann : LibTreeSitter::TSNode?, source : String, constants : Hash(String, String),
                                current_class : String, named : Bool) : Tuple(String?, String?, Bool?)
      return {nil, nil, nil} unless ann
      name = default = nil
      required : Bool? = named ? true : nil
      unknown_default = false
      each_binding_argument(ann, source) do |key, val|
        case key
        when "name", "value"
          name = resolve_annotation_string_value(val, source, constants, current_class)
        when "defaultValue"
          default = resolve_annotation_string_value(val, source, constants, current_class)
          unknown_default = default.nil? && !NO_DEFAULT.includes?(Noir::TreeSitter.node_text(val, source))
        when "required"
          required = binding_boolean(val, source)
        end
      end
      required = nil if unknown_default && required
      {name, default, required}
    end

    private def binding_boolean(node : LibTreeSitter::TSNode, source : String, depth = 0) : Bool?
      return if depth > 16
      case Noir::TreeSitter.node_type(node)
      when "true"  then true
      when "false" then false
      when "unary_expression"
        operator = Noir::TreeSitter.field(node, "operator") || return
        return unless Noir::TreeSitter.node_type(operator) == "!"
        operand = Noir::TreeSitter.field(node, "operand") || return
        value = binding_boolean(operand, source, depth + 1)
        !value unless value.nil?
      when "parenthesized_expression"
        child = Noir::TreeSitter.first_named_arg(node) || return
        binding_boolean(child, source, depth + 1)
      end
    end

    private def optional_type?(name : String, class_fields : Hash(String, Array(FieldInfo))) : Bool
      name == "java.util.Optional" || (name == "Optional" && !class_fields.has_key?(name))
    end

    private def unwrap_optional(type_name : String, class_fields : Hash(String, Array(FieldInfo))) : String
      return type_name unless type_name.starts_with?("Optional") || type_name.starts_with?("java.util.Optional")
      return type_name unless type_name.ends_with?('>') && (open = type_name.index('<'))
      wrapper = type_name[...open].rstrip
      return type_name unless optional_type?(wrapper, class_fields)
      type_name[(open + 1)...-1].strip
    end

    private def literal_default(field : FieldInfo) : String
      field.init_value.empty? ? "" : Noir::JvmLiteral.value_of(field.init_value)
    end

    private def multipart_element?(element : String, class_fields : Hash(String, Array(FieldInfo))) : Bool
      case element
      when "Part", "MultipartFile" then !class_fields.has_key?(element)
      else                              MULTIPART_TYPES.includes?(element)
      end
    end

    # Field types have already had modifiers and type annotations removed.
    private def paging_property?(type_name : String) : Bool
      return JvmTsHelpers::PAGING_TYPES.includes?(simple_name(type_name)) unless type_name.ends_with?('>') || type_name.ends_with?(']')
      JvmTsHelpers::PAGING_TYPES.includes?(simple_type_name(type_name))
    end

    private def pageable_type?(type_name : String) : Bool
      type_name == "Pageable" || type_name == "org.springframework.data.domain.Pageable"
    end

    # Read the annotation once. Its positional value aliases size.
    private def pageable_defaults(ann : LibTreeSitter::TSNode?, source : String, constants : Hash(String, String), current_class : String)
      page = size = sort = ""
      descending = false
      each_binding_argument(ann, source) do |name, val|
        case name
        when "size", "value" then size = page_number(val, source)
        when "page"          then page = page_number(val, source)
        when "direction"     then descending = enum_constant(val, source) == "DESC"
        when "sort"          then sort = pageable_sort(val, source, constants, current_class)
        end
      end
      sort += ",desc" if descending && !sort.empty?
      {page, size, sort}
    end

    private def pageable_sort(node : LibTreeSitter::TSNode, source : String, constants : Hash(String, String), current_class : String) : String
      unless Noir::TreeSitter.node_type(node) == "element_value_array_initializer"
        return resolve_annotation_string_value(node, source, constants, current_class) || ""
      end
      fields = [] of String
      Noir::TreeSitter.each_named_arg(node) do |field|
        fields << (resolve_annotation_string_value(field, source, constants, current_class) || return "")
      end
      fields.join(',')
    end

    private def page_number(node : LibTreeSitter::TSNode, source : String) : String
      kind = Noir::TreeSitter.node_type(node)
      while kind == "parenthesized_expression"
        node = Noir::TreeSitter.first_named_arg(node) || return ""
        kind = Noir::TreeSitter.node_type(node)
      end
      return "" unless kind.ends_with?("_integer_literal")
      text = Noir::TreeSitter.node_text(node, source)
      return text if kind == "decimal_integer_literal" && !text.includes?('_')
      text.to_i?(underscore: true, prefix: true, leading_zero_is_octal: true).try(&.to_s) || ""
    end

    private def supplied_model_attribute_param?(arg_name : String,
                                                type_name : String,
                                                model_attribute_name : String?,
                                                model_attributes : Array(ModelAttributeSupplier)) : Bool
      return false if model_attributes.empty?

      param_type = simple_type_name(type_name)
      model_attributes.any? do |supplier|
        supplier.type_name == param_type &&
          (supplier.name == arg_name || (!model_attribute_name.nil? && supplier.name == model_attribute_name))
      end
    end

    # Return whether Spring binds one value and whether it is a multipart
    # upload. Keep qualification until servlet parts are distinct from DTOs.
    private def parameter_kind(type_name : String, class_fields : Hash(String, Array(FieldInfo))) : Tuple(Bool, Bool)
      base = type_name.strip
      if base.ends_with?('>') && (open = base.index('<')) && collection_type?(base[...open].rstrip)
        base = base[(open + 1)...-1].strip
      end
      base = base.gsub(/\[\s*\]/, "") if base.includes?('[')
      multipart = multipart_element?(base, class_fields)
      {multipart || SIMPLE_PARAM_TYPES.includes?(simple_name(base)), multipart}
    end

    # Request accessors use the same literal expressions as annotations.
    # Without an annotation constant table, require an entirely literal key.
    private def resolve_annotation_string_value(node : LibTreeSitter::TSNode,
                                                source : String,
                                                constants : Hash(String, String)? = nil,
                                                current_class : String = "",
                                                depth = 0) : String?
      return if depth > 16

      case Noir::TreeSitter.node_type(node)
      when "string_literal"
        decode_string_literal(node, source)
      when "identifier", "field_access", "scoped_identifier"
        return unless constants
        text = Noir::TreeSitter.node_text(node, source)
        if text.starts_with?("org.springframework.http.HttpHeaders.")
          return normalise_http_header_constant(text.lchop("org.springframework.http."))
        end
        return normalise_http_header_constant(text) if text.starts_with?("HttpHeaders.")

        resolve_constant_reference(text, constants, current_class)
      when "binary_expression"
        operator = Noir::TreeSitter.field(node, "operator") || return
        return unless Noir::TreeSitter.node_text(operator, source) == "+"
        left = Noir::TreeSitter.field(node, "left")
        right = Noir::TreeSitter.field(node, "right")
        return unless left && right

        left_value = resolve_annotation_string_value(left, source, constants, current_class, depth + 1)
        right_value = resolve_annotation_string_value(right, source, constants, current_class, depth + 1)
        return unless left_value && right_value

        "#{left_value}#{right_value}"
      when "parenthesized_expression"
        Noir::TreeSitter.each_named_child(node) do |child|
          if value = resolve_annotation_string_value(child, source, constants, current_class, depth + 1)
            return value
          end
        end
      end
    end

    private def resolve_constant_reference(name : String,
                                           constants : Hash(String, String),
                                           current_class : String) : String?
      unless current_class.empty?
        if resolved = constants["#{current_class}.#{name}"]?
          return resolved
        end
      end

      constants[name]?
    end

    # `HttpHeaders.X_FRAME_OPTIONS` → `X-Frame-Options`.
    def normalise_http_header_constant(raw : String) : String
      return raw unless raw.starts_with?("HttpHeaders.")
      header_key = raw["HttpHeaders.".size..]
      normalised = header_key.split('_').map(&.capitalize).join('-')
      HTTP_HEADER_SPECIAL_CASES[normalised]? || normalised
    end

    private def scan_string_body_keys(method : LibTreeSitter::TSNode,
                                      source : String,
                                      body_name : String,
                                      sink : Array(Param))
      return unless body = Noir::TreeSitter.field(method, "body")
      return if reassigned?(method, source, body_name)

      parsed_locals = {} of String => Bool
      Noir::TreeSitter.walk(body) do |node|
        next unless Noir::TreeSitter.node_type(node) == "variable_declarator"
        next unless local = Noir::TreeSitter.field(node, "name")
        name = Noir::TreeSitter.node_text(local, source)
        # A name reused in another block cannot identify one parsed object.
        parsed_locals[name] = !parsed_locals.has_key?(name) && json_body_parse?(node, source, body_name)
      end

      accessors = MAP_ACCESSORS.to_h { |accessor| {accessor, "json"} }
      parsed_locals.each do |name, parsed|
        next if !parsed || reassigned?(method, source, name)
        scan_accessor_calls(method, source, name, accessors, sink)
      end
    end

    # Recognize locals created by a supported JSON parser from the raw body.
    # JSON-simple yields a JSONObject from `new JSONParser().parse(body)`;
    # Jackson yields a JsonNode from `ObjectMapper.readTree(body)`.
    private def json_body_parse?(declaration : LibTreeSitter::TSNode, source : String, body_name : String) : Bool
      return false unless value = Noir::TreeSitter.field(declaration, "value")
      if Noir::TreeSitter.node_type(value) == "cast_expression"
        return false unless value = Noir::TreeSitter.field(value, "value")
      end
      return false unless Noir::TreeSitter.node_type(value) == "method_invocation"
      name = Noir::TreeSitter.field(value, "name")
      receiver = Noir::TreeSitter.field(value, "object")
      args = Noir::TreeSitter.field(value, "arguments")
      return false unless name && receiver && args
      return false unless arg = Noir::TreeSitter.first_named_arg(args)
      return false unless Noir::TreeSitter.node_type(arg) == "identifier" && Noir::TreeSitter.node_text(arg, source) == body_name

      case Noir::TreeSitter.node_text(name, source)
      when "parse"
        return false unless Noir::TreeSitter.node_type(receiver) == "object_creation_expression"
        return false unless parser_type = Noir::TreeSitter.field(receiver, "type")
        {"JSONParser", "org.json.simple.parser.JSONParser"}.includes?(Noir::TreeSitter.node_text(parser_type, source))
      when "readTree"
        return false unless Noir::TreeSitter.node_type(receiver) == "identifier"
        return false unless parent = Noir::TreeSitter.parent(declaration)
        return false unless Noir::TreeSitter.node_type(parent) == "local_variable_declaration"
        type = Noir::TreeSitter.field(parent, "type")
        type.try { |node| {"JsonNode", "com.fasterxml.jackson.databind.JsonNode"}.includes?(Noir::TreeSitter.node_text(node, source)) } || false
      else
        false
      end
    end

    # Walk a method body for `<arg>.<accessor>("x")` calls
    # (`request.getParameter("x")`, `params.get("key")`), turning each into
    # a Param whose location `accessors` maps the accessor to. `arg_name` is
    # the declared parameter. A same-class helper the handler hands the
    # argument to (`getKeys(keysStr, params)`) is read one level deep under
    # the name its own parameter gives it; a helper of another class is not.
    private def scan_accessor_calls(method : LibTreeSitter::TSNode,
                                    source : String,
                                    arg_name : String,
                                    accessors : Hash(String, String),
                                    sink : Array(Param),
                                    depth : Int32 = 0)
      body = Noir::TreeSitter.field(method, "body")
      return unless body
      Noir::TreeSitter.walk(body) do |node|
        next unless Noir::TreeSitter.node_type(node) == "method_invocation"
        name = Noir::TreeSitter.field(node, "name")
        args = Noir::TreeSitter.field(node, "arguments")
        next unless name && args
        method_name = Noir::TreeSitter.node_text(name, source)
        obj = Noir::TreeSitter.field(node, "object").try { |receiver| Noir::TreeSitter.unwrap_expression(receiver) }

        if obj && Noir::TreeSitter.node_type(obj) == "identifier" && Noir::TreeSitter.node_text(obj, source) == arg_name
          next unless format = accessors[method_name]?
          next unless key = Noir::TreeSitter.first_named_arg(args)
          next unless param_name = resolve_annotation_string_value(key, source)
          next if param_name.empty?
          # Match legacy dedupe: same-name params collapse.
          next if sink.any? { |p| p.name == param_name && p.param_type == format }
          sink << Param.new(param_name, "", format)
        elsif depth == 0 && (obj.nil? || Noir::TreeSitter.node_type(obj) == "this")
          positions = [] of Int32
          count = 0
          Noir::TreeSitter.each_named_arg(args) do |arg|
            arg = Noir::TreeSitter.unwrap_expression(arg)
            positions << count if Noir::TreeSitter.node_type(arg) == "identifier" && Noir::TreeSitter.node_text(arg, source) == arg_name
            count += 1
          end
          next if positions.empty?
          next unless helper = same_class_method(method, source, method_name, count)
          helper_params = [] of String
          Noir::TreeSitter.field(helper, "parameters").try do |fparams|
            Noir::TreeSitter.each_named_child(fparams) do |fp|
              next unless Noir::TreeSitter.node_type(fp) == "formal_parameter"
              helper_params << (Noir::TreeSitter.field(fp, "name").try { |n| Noir::TreeSitter.node_text(n, source) } || "")
            end
          end
          positions.each do |position|
            next unless helper_name = helper_params[position]?
            scan_accessor_calls(helper, source, helper_name, accessors, sink, depth + 1)
          end
        end
      end
    end

    # Whether `method`'s body assigns `name` (`body = loadOther();`).
    private def reassigned?(method : LibTreeSitter::TSNode, source : String, name : String) : Bool
      return false unless body = Noir::TreeSitter.field(method, "body")
      found = false
      Noir::TreeSitter.walk(body) do |node|
        next if found || Noir::TreeSitter.node_type(node) != "assignment_expression"
        left = Noir::TreeSitter.field(node, "left")
        found = true if left && Noir::TreeSitter.node_type(left) == "identifier" && Noir::TreeSitter.node_text(left, source) == name
      end
      found
    end

    # The only method named `name` with `arity` formal parameters declared
    # in `method`'s own class body; nil when there is none or overloads
    # make it ambiguous.
    private def same_class_method(method : LibTreeSitter::TSNode, source : String, name : String, arity : Int32) : LibTreeSitter::TSNode?
      return unless class_body = Noir::TreeSitter.parent(method)
      found : LibTreeSitter::TSNode? = nil
      Noir::TreeSitter.each_named_child(class_body) do |member|
        next unless Noir::TreeSitter.node_type(member) == "method_declaration"
        next unless Noir::TreeSitter.field(member, "name").try { |n| Noir::TreeSitter.node_text(n, source) } == name
        params = 0
        Noir::TreeSitter.field(member, "parameters").try do |fparams|
          Noir::TreeSitter.each_named_child(fparams) { |fp| params += 1 if Noir::TreeSitter.node_type(fp) == "formal_parameter" }
        end
        next unless params == arity
        return if found
        found = member
      end
      found
    end
  end

  # Builds the DTO field index for a given source file by combining:
  #
  #   1. in-file class/interface declarations,
  #   2. every `.java` in the same directory (same Java package), and
  #   3. files reachable through the `import` statements, resolved
  #      against a source root inferred from the current file's
  #      `package ...;` declaration.
  #
  # Each file's extraction is memoised so the per-file loop in
  # `spring.cr` doesn't re-read and re-parse DTOs over and over when
  # many controllers share the same package.
  class TreeSitterJavaDtoIndex
    alias Index = Hash(String, Array(TreeSitterJavaParameterExtractor::FieldInfo))

    # Process-wide shared cache of DTO field extractions, keyed by
    # absolute file path. Multiple Java analyzers (Spring, JAX-RS,
    # Quarkus, Dropwizard, Micronaut) typically scan the same
    # codebase concurrently — without sharing, each builds its own
    # `DtoIndex` and re-parses every DTO file independently.
    # Promoting the cache to class scope means the Nth analyzer
    # picks up the previously-extracted fields for free.
    #
    # File contents don't change *during* a run, which is what makes the
    # sharing safe. They do change *between* runs, and the key is a path,
    # so the entry from the previous scan of that path is what a second
    # scan reads. That is a scan-lifetime cache wearing a process-lifetime
    # coat, and it is why the registration below exists.
    @@shared_cache = Hash(String, Index).new
    # Per-file `class -> superclass simple name` map, cached alongside
    # the field index so a file is parsed once for both. Drives the
    # cross-file inheritance merge below.
    @@shared_super_cache = Hash(String, Hash(String, String)).new
    @@shared_cache_mutex = Mutex.new
    # `{fields, supers, origin}` merged over a package's files, or over the
    # files of one on-demand import.
    alias Layer = {Index, Hash(String, String), Hash(String, String)}
    @@package_layers = Hash(String, Layer).new
    # Set once any extracted class has a `@JsonUnwrapped` field: until then
    # `flatten_unwrapped!` has nothing to do and skips its walk of the index.
    @@any_unwrap = false

    # Filesystem-derived memos must not survive into a second scan in the
    # same process (library use, watch mode, a CI daemon scanning one
    # checkout across a `git pull`). Same reasoning, same mechanism as
    # `ImportGraph`'s registration — this cache was simply never wired up,
    # so `ExtractionResultCache.clear_all` at the top of `analysis_endpoints`
    # did not reach it.
    #
    # The observable failure: scan a Spring app whose `PersonDto` has
    # `{name, email}`, change it to `{name, phone}`, scan the same path
    # again in the same process, and every endpoint taking that DTO as a
    # body still reports the deleted `email` and omits the added `phone`.
    Noir::ExtractionResultCache.register_clearer { clear_cache! }

    def self.clear_cache!
      @@shared_cache_mutex.synchronize do
        @@shared_cache.clear
        @@shared_super_cache.clear
        @@package_layers.clear
        @@any_unwrap = false
      end
    end

    def initialize
    end

    # Build the DTO index visible to the Spring controller at `path`.
    # Callers pass `content` (already read once) to avoid a redundant
    # disk read for the current file. Cross-file traversal is
    # delegated to `Noir::ImportGraph` so this stays a thin
    # language-specific cache.
    def build_for(path : String, content : String) : Index
      Noir::TreeSitter.parse_java(content) do |root|
        return build_for_with_root(path, content, root)
      end
      Index.new
    end

    # `build_for_with_root(path, content, root)` — same as
    # `build_for` but uses a pre-parsed root for the current file's
    # extractions (`extract_package_name`, `extract_imports`, the
    # current file's `extract_class_fields`). Sibling files still
    # parse independently — but sibling parses go through the
    # process-wide cache so concurrent analyzers don't double-up.
    def build_for_with_root(path : String, content : String, root : LibTreeSitter::TSNode) : Index
      package_name = TreeSitterJavaParameterExtractor.extract_package_name_from(root, content)
      imports = TreeSitterJavaParameterExtractor.extract_imports_from(root, content)

      # Seed the shared caches for the current file from the
      # already-parsed root so this and any concurrent analyzer's
      # `related_files` loop reuses it.
      cached_file(path) || begin
        fields = TreeSitterJavaParameterExtractor.extract_class_fields_from(root, content)
        supers = TreeSitterJavaParameterExtractor.extract_class_supertypes_from(root, content)
        cache_file(path, fields, supers)
      end

      # `supers[class] = superclass simple name`, `origin[class] = the
      # file that defined it`. The latter lets the inheritance pass
      # resolve a superclass through the *subclass's* imports — Owner
      # imports `model.Person`, even though the controller that pulled
      # Owner in never mentions the `model` package.
      #
      # The same first-wins merge over the same files as walking
      # `related_files` (the file itself, its package, its imports), with the
      # package and each on-demand import merged once instead of once per
      # controller.
      result, supers, origin = package_layer(File.dirname(path))
      Noir::ImportGraph.visit_file(path, Set(String).new) do |own|
        own_fields, own_supers = load_file(own)
        own_fields.each do |name, fs|
          result[name] = fs
          origin[name] = own
        end
        own_supers.each do |name, sup|
          supers[name] = sup
          origin[name] = own
        end
      end
      imports.each do |imp|
        if imp.wildcard?
          absorb_layer!(result, supers, origin, import_layer(path, package_name, imp))
        else
          Noir::ImportGraph.import_files(path, package_name, [imp], "java") do |file|
            fields, file_supers = load_file(file)
            absorb!(result, supers, origin, fields, file_supers, file)
          end
        end
      end

      pull_superclass_files!(result, supers, origin, File.dirname(path)) unless supers.empty?
      # The passes below walk every visible class once per controller.
      flatten_unwrapped!(result, origin)
      resolve_inheritance!(result, supers)
      result
    end

    # Replace every `@JsonUnwrapped` field with its type's properties
    # (prefix/suffix applied to the JSON name; the form name keeps the
    # nested `outer.inner` path a data binder would use). Runs on each
    # class's own fields, before inheritance merging, so every unwrapped
    # type is resolved the way Java resolves it from the file that declares
    # the field. A field whose type can't be pinned to one class, whose
    # affix isn't a literal, or that unwraps into itself is dropped: its own
    # name is never a key on the wire.
    private def flatten_unwrapped!(result : Index, origin : Hash(String, String))
      return unless @@shared_cache_mutex.synchronize { @@any_unwrap }
      scopes = Hash(String, {String, Array(Noir::ImportGraph::ImportRef)}).new
      result.keys.each do |cls|
        next unless result[cls].any?(&.unwrap)
        file = origin[cls]? || next
        result[cls] = unwrapped_fields(file, cls, scopes, [] of {String, String}) || [] of TreeSitterJavaParameterExtractor::FieldInfo
      end
    end

    # `cls` (declared in `file`) with its unwrapped fields expanded; nil
    # when it is not found or already on the expansion path (a cycle).
    private def unwrapped_fields(file : String, cls : String,
                                 scopes : Hash(String, {String, Array(Noir::ImportGraph::ImportRef)}),
                                 path : Array({String, String})) : Array(TreeSitterJavaParameterExtractor::FieldInfo)?
      return if path.includes?({file, cls}) || path.size > MAX_UNWRAP_DEPTH
      own = load_file(file)[0][cls]? || return

      path << {file, cls}
      flat = [] of TreeSitterJavaParameterExtractor::FieldInfo
      own.each do |field|
        unless unwrap = field.unwrap
          flat << field
          next
        end
        prefix, suffix = unwrap
        next unless prefix && suffix
        target = unwrap_target(field)
        target_file = type_file_for(file, target, scopes) || next
        inner_fields = unwrapped_fields(target_file, target, scopes, path) || next
        inner_fields.each do |inner|
          inlined = TreeSitterJavaParameterExtractor::FieldInfo.new("#{field.name}.#{inner.name}", inner.access_modifier,
            inner.has_setter?, inner.init_value, "#{prefix}#{inner.json_name}#{suffix}", inner.type_name, json_ignored: field.json_ignored? || inner.json_ignored?, record_component: field.record_component?)
          # Inlined into this class, so under this class's root.
          inlined.json_root = field.json_root
          flat << inlined
        end
      end
      path.pop
      flat
    end

    MAX_UNWRAP_DEPTH = 8

    private def unwrap_field?(fields : Index) : Bool
      fields.each_value.any? { |fs| fs.any?(&.unwrap) }
    end

    private def unwrap_target(field : TreeSitterJavaParameterExtractor::FieldInfo) : String
      name = field.type_name.split('<', 2).first.strip
      name.rpartition('.').last
    end

    # The file declaring the type `simple` as seen from `file`, in Java's
    # order: the file itself, a single-type import, the same package, then
    # on-demand imports (nil when none or more than one match).
    private def type_file_for(file : String, simple : String,
                              scopes : Hash(String, {String, Array(Noir::ImportGraph::ImportRef)})) : String?
      return file if load_file(file)[0].has_key?(simple)

      package_name, imports = scopes[file] ||= file_package_imports(file)
      basename = "#{simple}.java"
      if single = imports.find { |imp| !imp.wildcard? && imp.path.rpartition('.').last == simple }
        found = nil
        Noir::ImportGraph.related_files(file, package_name, [single], "java") { |f| found ||= f if Noir::ImportGraph.fqn_file?(f, single.path, "java") }
        return found
      end

      dir = File.dirname(file)
      candidates = [] of String
      Noir::ImportGraph.related_files(file, package_name, imports.select(&.wildcard?), "java") do |f|
        candidates << f if File.basename(f) == basename
      end
      candidates.find { |f| File.dirname(f) == dir } || (candidates.first if candidates.size == 1)
    end

    # A copy of the package-wide merge, built on first use per directory.
    private def package_layer(dir : String) : Layer
      layer = merged_layer(dir) do |visit|
        Noir::ImportGraph.package_files(dir, "java") { |file| visit.call(file) }
      end
      {layer[0].dup, layer[1].dup, layer[2].dup}
    end

    # The merge of the files one on-demand import resolves to, shared by
    # every file that resolves it from the same source root.
    private def import_layer(path : String, package_name : String, import : Noir::ImportGraph::ImportRef) : Layer
      key = "#{Noir::ImportGraph.source_root_for(path, package_name)}\0#{import.path}"
      merged_layer(key) do |visit|
        Noir::ImportGraph.import_files(path, package_name, [import], "java") { |file| visit.call(file) }
      end
    end

    private def merged_layer(key : String, & : (String -> Nil) -> Nil) : Layer
      if layer = @@shared_cache_mutex.synchronize { @@package_layers[key]? }
        return layer
      end
      fields = Index.new
      supers = Hash(String, String).new
      origin = Hash(String, String).new
      yield ->(file : String) do
        file_fields, file_supers = load_file(file)
        absorb!(fields, supers, origin, file_fields, file_supers, file)
        nil
      end
      @@shared_cache_mutex.synchronize { @@package_layers[key] ||= {fields, supers, origin} }
    end

    # `absorb!` of every file of `layer` in turn: a name already in `result`
    # already has an `origin`, so the layer's first file for a name is the one
    # that file-by-file merging would record.
    private def absorb_layer!(result : Index, supers : Hash(String, String), origin : Hash(String, String), layer : Layer)
      layer[0].each do |name, fs|
        next if result.has_key?(name)
        result[name] = fs
        origin[name] ||= layer[2][name]
      end
      layer[1].each do |name, sup|
        supers[name] ||= sup
        origin[name] ||= layer[2][name]
      end
    end

    # Pull a file's `{fields, supertypes}` from the shared cache,
    # parsing it once on a miss. Both maps are populated together so a
    # DTO file is never parsed twice.
    private def load_file(file : String) : {Index, Hash(String, String)}
      if cached = cached_file(file)
        return cached
      end

      fields = Index.new
      supertypes = Hash(String, String).new
      body = file_body(file)
      Noir::TreeSitter.parse_java(body) do |root|
        fields = TreeSitterJavaParameterExtractor.extract_class_fields_from(root, body)
        supertypes = TreeSitterJavaParameterExtractor.extract_class_supertypes_from(root, body)
      end

      # Multiple analyzers may race here on a cache miss — the `||=`
      # keeps whichever wrote first; the loser silently discards its
      # parse. Acceptable cost vs the per-file lock complexity that
      # strict single-parse would require.
      cache_file(file, fields, supertypes)
    rescue IO::Error
      {Index.new, Hash(String, String).new}
    end

    private def cached_file(path : String) : {Index, Hash(String, String)}?
      fields, supers = @@shared_cache_mutex.synchronize do
        {@@shared_cache[path]?, @@shared_super_cache[path]?}
      end
      {fields, supers} if fields && supers
    end

    private def cache_file(path : String, fields : Index, supers : Hash(String, String)) : {Index, Hash(String, String)}
      @@shared_cache_mutex.synchronize do
        cached_fields = @@shared_cache[path] ||= fields
        cached_supers = @@shared_super_cache[path] ||= supers
        @@any_unwrap ||= unwrap_field?(cached_fields)
        {cached_fields, cached_supers}
      end
    end

    private def file_body(file : String) : String
      CodeLocator.instance.read_source(file) || ""
    end

    private def absorb!(result : Index,
                        supers : Hash(String, String),
                        origin : Hash(String, String),
                        fields : Index,
                        file_supers : Hash(String, String),
                        file : String)
      fields.each do |name, fs|
        unless result.has_key?(name)
          result[name] = fs
          origin[name] ||= file
        end
      end
      file_supers.each do |name, sup|
        supers[name] ||= sup
        origin[name] ||= file
      end
    end

    # Merge inherited fields into each subclass. First pulls in the
    # files that define still-unresolved superclasses (following
    # `extends` edges the controller never imported directly), then
    # folds each `extends` chain into a single flattened field list.
    private def resolve_inheritance!(result : Index, supers : Hash(String, String))
      return if supers.empty?

      memo = Hash(String, Array(TreeSitterJavaParameterExtractor::FieldInfo)).new
      (result.keys.to_set | supers.keys.to_set).each do |cls|
        merged = effective_fields(cls, result, supers, memo, Set(String).new)
        result[cls] = merged unless merged.empty?
      end
    end

    private def pull_superclass_files!(result : Index,
                                       supers : Hash(String, String),
                                       origin : Hash(String, String),
                                       package_dir : String)
      attempted = Set(String).new
      pending = supers.keys.to_a
      cursor = 0
      iterations = 0

      until cursor >= pending.size || iterations > MAX_INHERITANCE_RESOLUTIONS
        iterations += 1
        cls = pending[cursor]
        cursor += 1
        sup = supers[cls]?
        next unless sup
        # Already loaded (has fields or a recorded super) — its own
        # `extends` edge, if any, is queued separately.
        next if result.has_key?(sup) || supers.has_key?(sup)
        # Resolve each distinct superclass name at most once, even if
        # several subclasses share it or its file defines nothing
        # useful.
        next unless attempted.add?(sup)
        file = origin[cls]?
        next unless file

        pending.concat(load_superclass_files(result, supers, origin, file, package_dir))
      end
    end

    # Walk the subclass file's own related files (siblings + imports)
    # and absorb any classes not seen yet. Returns the names added so
    # the caller can chase their `extends` edges in turn.
    private def load_superclass_files(result : Index,
                                      supers : Hash(String, String),
                                      origin : Hash(String, String),
                                      subclass_file : String,
                                      package_dir : String) : Array(String)
      added = [] of String
      package_name, imports = file_package_imports(subclass_file)

      absorb_new = ->(file : String) do
        fields, file_supers = load_file(file)
        fields.each do |name, fs|
          unless result.has_key?(name)
            result[name] = fs
            origin[name] ||= file
            added << name
          end
        end
        file_supers.each do |name, sup|
          unless supers.has_key?(name)
            supers[name] = sup
            origin[name] ||= file
            added << name
          end
        end
      end
      # Every class of `package_dir` is already in `result` and `supers`
      # (`package_layer`), so only the subclass file's imports can add one.
      if File.dirname(subclass_file) == package_dir
        Noir::ImportGraph.import_files(subclass_file, package_name, imports, "java") { |file| absorb_new.call(file) }
      else
        Noir::ImportGraph.related_files(subclass_file, package_name, imports, "java") { |file| absorb_new.call(file) }
      end

      added
    end

    private def file_package_imports(file : String) : {String, Array(Noir::ImportGraph::ImportRef)}
      package_name = ""
      imports = [] of Noir::ImportGraph::ImportRef
      body = file_body(file)
      Noir::TreeSitter.parse_java(body) do |root|
        package_name = TreeSitterJavaParameterExtractor.extract_package_name_from(root, body)
        imports = TreeSitterJavaParameterExtractor.extract_imports_from(root, body)
      end
      {package_name, imports}
    rescue IO::Error
      {"", [] of Noir::ImportGraph::ImportRef}
    end

    # Own fields plus the (already-flattened) superclass fields, deduped
    # by name so an overriding field wins. `visiting` guards against
    # `extends` cycles; `memo` keeps the walk linear.
    private def effective_fields(cls : String,
                                 result : Index,
                                 supers : Hash(String, String),
                                 memo : Hash(String, Array(TreeSitterJavaParameterExtractor::FieldInfo)),
                                 visiting : Set(String)) : Array(TreeSitterJavaParameterExtractor::FieldInfo)
      if cached = memo[cls]?
        return cached
      end

      own = result[cls]? || [] of TreeSitterJavaParameterExtractor::FieldInfo
      sup = supers[cls]?

      # Stop when there's no usable superclass to merge: missing, the
      # class itself, or already on the current resolution path (cycle
      # guard). Written as a positive `if` (rather than `unless` with a
      # negated condition) so `sup` still narrows to non-nil below.
      if sup.nil? || sup == cls || visiting.includes?(cls)
        memo[cls] = own
        return own
      end

      visiting << cls
      parent = effective_fields(sup, result, supers, memo, visiting)
      visiting.delete(cls)

      if parent.empty?
        memo[cls] = own
        return own
      end

      names = own.map(&.name).to_set
      combined = own.dup
      parent.each do |field|
        combined << field unless names.includes?(field.name)
      end
      memo[cls] = combined
      combined
    end

    # Backstop against pathological `extends` graphs — far above any
    # real DTO hierarchy depth/fan-out.
    MAX_INHERITANCE_RESOLUTIONS = 512
  end
end
