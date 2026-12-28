require "../ext/tree_sitter/tree_sitter"
require "../models/endpoint"
require "../models/code_locator"
require "./extraction_result_cache"
require "./import_graph"
require "../utils/text_file"
require "../utils/jvm_literal"
require "../utils/jackson_naming"
require "./jvm_ts_helpers"
require "./kotlin_spring_request_reads"

module Noir
  # Tree-sitter-backed parameter extractor for Kotlin Spring.
  #
  # Mirrors `TreeSitterJavaParameterExtractor` for the Kotlin AST
  # (parameter modifiers come before the parameter, primary
  # constructor properties carry DTO fields, annotation arguments
  # use `value_arguments` instead of `annotation_argument_list`).
  #
  # Covered:
  #
  #   * `@PathVariable` (skipped — URL carries it)
  #   * `@RequestBody` / messaging `@Payload` — defaults to "json" (or "form" via consumes=)
  #   * `@RequestParam(value/name = "x", defaultValue = "y")` — query
  #   * `@RequestHeader(value/name = "x")` / messaging `@Header` — header, including
  #     `HttpHeaders.X_FOO` constant normalisation
  #   * `@CookieValue(name = "lorem", defaultValue = "ipsum")` — cookie
  #   * Primitive types (Long/Int/String/Boolean/MultipartFile) emit
  #     directly with the declared parameter name
  #   * User-defined classes — DTO field expansion via the
  #     caller-supplied `class_fields` index. Kotlin DTOs are usually
  #     `data class Foo(val a, var b)` — properties live on the
  #     primary constructor and are all exposed as if they were
  #     `public` fields with synthesised setters.
  #   * `params = ["x=v"]` and `headers = ["X-H=v"]` on the method's
  #     mapping annotation synthesise extra `Param`s. `params=` for
  #     GET/HEAD/OPTIONS is "query"; otherwise "form" (matches Spring's
  #     dispatch convention).
  #
  # Not covered yet (see #1298):
  #   * Raw servlet input stream decoding.
  #   * Meta-annotations (custom annotations composing `@RequestMapping`).
  module TreeSitterKotlinParameterExtractor
    extend self
    extend JvmTsHelpers::Modifiers
    extend JvmTsHelpers::KotlinDecls

    # Scalar types Spring binds from a single request value. Type names
    # are first resolved to their leaf identifier by `leaf_type_name`
    # (so `List<Long>` reduces to `List`); annotated request params emit
    # by name regardless of type. Mirrors the Java extractor's
    # `SIMPLE_PARAM_TYPES` so `@RequestParam ids: List<Long>` surfaces
    # instead of being silently dropped.
    PRIMITIVE_TYPES = Set{
      "long", "int", "integer", "short", "byte",
      "char", "character", "boolean", "string",
      "float", "double", "number",
      "bigdecimal", "biginteger", "uuid",
      "date", "localdate", "localdatetime", "localtime", "instant",
      "multipartfile",
    }

    # Parameter annotations whose value is supplied by a Spring argument
    # resolver, not bound from the HTTP request the client controls. A
    # parameter carrying one of these is NOT an attack-surface input
    # even when its type is a bindable DTO (the classic
    # `@AuthenticationPrincipal user: User`, or a custom meta-annotation
    # like `@CurrentUser`), so it must be excluded from the un-annotated
    # implicit-binding path that would otherwise expand its DTO fields
    # into phantom params. Validation annotations (`@Valid`, …) are
    # intentionally absent — they leave binding semantics untouched.
    HEADER_MAP_TYPES = Set{"HttpHeaders", "Map", "MutableMap", "MultiValueMap"}

    INJECTED_PARAM_ANNOTATIONS = Set{
      "AuthenticationPrincipal", "CurrentUser", "CurrentSecurityContext",
      "SessionAttribute", "RequestAttribute", "Value",
    }

    # Verbs whose `params = [...]` constraint emits as query
    # parameters. Anything else uses form data.
    QUERY_VERB_PARAMS = Set{"GET", "HEAD", "OPTIONS"}

    HTTP_HEADER_SPECIAL_CASES = {
      "Etag"             => "ETag",
      "Te"               => "TE",
      "Www-Authenticate" => "WWW-Authenticate",
      "X-Frame-Options"  => "X-Frame-Options",
    }

    # Alias the shared import-graph type so existing call sites stay
    # ergonomic while the cross-file traversal logic lives in
    # `Noir::ImportGraph` (#1107).
    alias ImportDecl = Noir::ImportGraph::ImportRef

    struct FieldInfo
      getter name : String
      getter access_modifier : String
      getter? has_setter : Bool
      getter init_value : String
      getter null_validation_groups : Array(String)
      getter? server_managed : Bool
      getter validation_annotations : Array(String)
      # True when `init_value` came from a `string_literal` node and was
      # therefore already decoded (quotes stripped) on the way in.
      getter? init_string_literal : Bool
      # Wire name in a JSON body: `@JsonProperty("display_name")`, else
      # `name` (or its `@JsonNaming` translation).
      property json_name : String
      # The JSON key is settled by `@JsonProperty` or the class `@JsonNaming`;
      # the module-wide Jackson default leaves it alone.
      property? json_name_fixed : Bool = false
      # The declaring class's `@JsonRootName`: the key the body is wrapped
      # in under `UNWRAP_ROOT_VALUE`.
      property json_root : String? = nil
      # Simple name of the declared type (`Sort` for `org.x.Sort?`), "" when unwritten.
      getter type_name : String
      # Named by the class-level `@JsonIgnoreProperties`: a JSON body never
      # binds it, form/query binding (`WebDataBinder`) still does.
      property? json_ignored : Bool = false

      def initialize(@name, @access_modifier, @has_setter, @init_value,
                     @null_validation_groups = [] of String, @server_managed = false,
                     @validation_annotations = [] of String,
                     @init_string_literal = false,
                     json_name : String? = nil, @type_name = "")
        @json_name = json_name || @name
        @json_name_fixed = !json_name.nil?
      end

      # Jackson renames apply to JSON bodies only.
      def name_for(format : String) : String
        format == "json" ? @json_name : @name
      end

      # A Kotlin property binds by its own name; Gson reads the same one.
      def field_name : String
        @name
      end

      # The request-ready value of this field's initializer, or "" when the
      # initializer is an expression with no literal form.
      #
      # `init_value` cannot be handed to `Noir::JvmLiteral.value_of` directly,
      # because Kotlin's collector stores mixed shapes: a `string_literal` is
      # decoded (`= "untitled"` -> `untitled`) while every other initializer
      # keeps its raw source (`= LocalDateTime.now()`). A decoded string is
      # indistinguishable from a bare identifier once stored, so running the
      # literal check over it erased every string default in a Kotlin DTO.
      # The flag is what tells the two apart. Java's collector keeps raw text
      # throughout, which is why its call site passes `init_value` straight in.
      def literal_default : String
        return @init_value if @init_string_literal
        Noir::JvmLiteral.value_of(@init_value)
      end

      def null_for_any_group?(groups : Array(String)) : Bool
        return false if groups.empty? || @null_validation_groups.empty?
        groups.any? { |group| @null_validation_groups.includes?(group) }
      end
    end

    # Extract `{class_name => [FieldInfo]}` from `source`. Kotlin DTO
    # fields can come from:
    #
    #   1. Primary constructor parameters declared with `val` / `var`
    #      (the common `data class Foo(val a: Int, var b: String)`
    #      idiom).
    #   2. `property_declaration` nodes inside the class body (`var`/
    #      `val` properties on regular classes).
    #
    # Properties are treated as setter-accessible by default — Kotlin
    # synthesises setters for `var`, and `val` properties usually
    # serialise just fine for our endpoint-fan-out purposes.
    def extract_class_fields(source : String) : Hash(String, Array(FieldInfo))
      results = Hash(String, Array(FieldInfo)).new
      Noir::TreeSitter.parse_kotlin(source) do |root|
        results = extract_class_fields_from(root, source)
      end
      results
    end

    # `_from(root, source, ...)` variants accept a pre-parsed root
    # so the Kotlin Spring analyzer can amortise the tree-sitter
    # parse across multiple extractions on the same file. Tree
    # lifetime is the caller's responsibility.
    def extract_class_fields_from(root : LibTreeSitter::TSNode, source : String) : Hash(String, Array(FieldInfo))
      results = Hash(String, Array(FieldInfo)).new
      each_class_fields(root, source) do |keys, fields|
        keys.each { |key| results[key] = fields } unless fields.empty?
      end
      results
    end

    # Yield each declaration separately so callers can detect ambiguous
    # names even when both classes are in the same source file.
    def each_class_fields(source : String, &block : Array(String), Array(FieldInfo) ->)
      Noir::TreeSitter.parse_kotlin(source) do |root|
        package = extract_package_name_from(root, source)
        each_class_fields(root, source) do |keys, fields|
          keys << "#{package}.#{keys.last}" unless package.empty?
          block.call(keys, fields)
        end
      end
    end

    private def each_class_fields(root : LibTreeSitter::TSNode, source : String, &block : Array(String), Array(FieldInfo) ->)
      walk_class_containers(root) do |decl|
        name = type_identifier_text(decl, source)
        next if name.empty?
        strategy, root_name, ignored = jackson_class_annotations(decl, source)
        fields = apply_json_naming(collect_class_fields(decl, source), strategy, root_name)
        unless ignored.empty?
          fields = fields.map do |field|
            field.json_ignored = true if ignored.includes?(field.json_name)
            field
          end
        end
        block.call(type_keys(decl, name, source), fields)
      end
    end

    # Index keys for a class: its simple name, plus `Outer.Inner` when it is
    # nested, the name a parameter written `Outer.Inner` resolves to.
    private def type_keys(decl : LibTreeSitter::TSNode, name : String, source : String) : Array(String)
      qualified = name
      node = decl
      while node = Noir::TreeSitter.parent(node)
        ty = Noir::TreeSitter.kotlin_node_type(node)
        next unless ty == "class_declaration" || ty == "object_declaration"
        outer = type_identifier_text(node, source)
        qualified = "#{outer}.#{qualified}" unless outer.empty?
      end
      qualified == name ? [name] : [name, qualified]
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

    # Not the `::class` inside the header's own annotations.
    CLASS_KEYWORD_RE = /(?<!::)(?<!\.)\b(?:class|object|interface)\b/

    # `@JsonIgnoreProperties("a", ...)` / `(value = ["a", ...])`. Its only
    # String-valued attribute is `value`.
    JSON_IGNORE_PROPERTIES_RE = /@(?:\w+\.)*JsonIgnoreProperties\s*\(([^)]*)\)/

    # `{@JsonNaming strategy, @JsonRootName, @JsonIgnoreProperties keys}` of a
    # class, from its own annotations or the lines directly above it. The keys
    # are empty under `allowSetters = true`, which still reads them.
    private def jackson_class_annotations(decl : LibTreeSitter::TSNode, source : String) : {String?, String?, Array(String)}
      text = Noir::TreeSitter.node_text(decl, source)
      header = text[0, mask_strings(text).index(CLASS_KEYWORD_RE) || 0]
      strategy = Noir::JacksonNaming.annotation_strategy(header)
      root = Noir::JacksonNaming.annotation_root_name(header)
      ignore_args = header.match(JSON_IGNORE_PROPERTIES_RE).try(&.[1])
      unless strategy && root && ignore_args
        leading = leading_annotation_lines(decl, source)
        strategy ||= Noir::JacksonNaming.annotation_strategy(leading)
        root ||= Noir::JacksonNaming.annotation_root_name(leading)
        ignore_args ||= leading.match(JSON_IGNORE_PROPERTIES_RE).try(&.[1])
      end
      ignored = [] of String
      if ignore_args && !ignore_args.matches?(/\ballowSetters\s*=\s*true\b/)
        ignore_args.scan(/"([^"\\]*)"/) { |match| ignored << match[1] }
      end
      {strategy, root, ignored}
    end

    # tree-sitter-kotlin leaves an annotation on its own line outside the
    # following `data class` node when another declaration precedes it, so
    # also read the annotation lines directly above the node. Comment lines
    # are stepped over, not read, and a line that declares a class of its own
    # (`@JsonRootName("a") data class A(...)`) ends the run.
    private def leading_annotation_lines(decl : LibTreeSitter::TSNode, source : String) : String
      before = source.byte_slice(0, LibTreeSitter.ts_node_start_byte(decl).to_i)
      kept = [] of String
      before.lines.reverse_each do |line|
        stripped = line.strip
        next if stripped.empty? || stripped.starts_with?("//") || stripped.starts_with?("/*") || stripped.starts_with?('*')
        break if !stripped.starts_with?('@') || mask_strings(stripped).matches?(CLASS_KEYWORD_RE)
        kept << stripped
      end
      kept.reverse.join('\n')
    end

    # `@Schema(description = "request class")` must not read as a `class`.
    private def mask_strings(text : String) : String
      text.gsub(/"(?:[^"\\]|\\.)*"/) { |literal| " " * literal.size }
    end

    # Map each class to the simple name of its superCLASS (the supertype
    # invoked with `()`, e.g. `class Owner : Person()` → `{"Owner" =>
    # "Person"}`). Interface supertypes (`: Foo` without parens) carry no
    # bindable fields and are skipped. Drives the DTO index's cross-file
    # inheritance merge so a command object that extends a base class
    # inherits its bindable fields.
    def extract_class_supertypes_from(root : LibTreeSitter::TSNode, source : String) : Hash(String, String)
      results = Hash(String, String).new
      walk_class_containers(root) do |decl|
        next unless Noir::TreeSitter.kotlin_node_type(decl) == "class_declaration"
        name = type_identifier_text(decl, source)
        next if name.empty?
        sup = superclass_name(decl, source)
        type_keys(decl, name, source).each { |key| results[key] = sup } unless sup.empty?
      end
      results
    end

    # The superclass simple name from a class declaration's supertype
    # list. Kotlin spells a base CLASS as a `constructor_invocation`
    # (`Person()`); interfaces are bare `user_type`s and are ignored.
    private def superclass_name(decl : LibTreeSitter::TSNode, source : String) : String
      count = LibTreeSitter.ts_node_named_child_count(decl)
      count.times do |i|
        child = LibTreeSitter.ts_node_named_child(decl, i.to_u32)
        ty = Noir::TreeSitter.kotlin_node_type(child)
        next unless ty.includes?("delegation")
        name = constructor_super_in(child, source, 0)
        return name unless name.empty?
      end
      ""
    end

    private def constructor_super_in(node : LibTreeSitter::TSNode, source : String, depth : Int32) : String
      return "" if depth > 4
      if Noir::TreeSitter.kotlin_node_type(node) == "constructor_invocation"
        Noir::TreeSitter.each_named_child(node) do |c|
          return leaf_type_name(c, source) if Noir::TreeSitter.kotlin_node_type(c) == "user_type"
        end
        return ""
      end
      Noir::TreeSitter.each_named_child(node) do |c|
        name = constructor_super_in(c, source, depth + 1)
        return name unless name.empty?
      end
      ""
    end

    # Walk method formal parameters + synthesised `params=`/`headers=`
    # constraints on the method's mapping annotation. Returns the
    # combined parameter list in the order the legacy analyzer
    # emitted them: formal-parameter sweep first, constraint sweep
    # appended.
    def extract_method_parameters_from(root : LibTreeSitter::TSNode,
                                       source : String,
                                       class_name : String,
                                       method_name : String,
                                       verb : String,
                                       parameter_format : String?,
                                       class_fields : Hash(String, Array(FieldInfo)),
                                       string_constants = Hash(String, String).new,
                                       local_string_constants = Hash(String, String).new,
                                       injected_annotations = Set(String).new,
                                       injected_types = Set(String).new) : Array(Param)
      method = find_function(root, source, class_name, method_name)
      return [] of Param unless method
      extract_method_parameters_from_method(
        method, source, verb, parameter_format, class_fields, string_constants, local_string_constants, injected_annotations,
        injected_types
      )
    end

    def extract_method_parameters_from_method(method : LibTreeSitter::TSNode,
                                              source : String,
                                              verb : String,
                                              parameter_format : String?,
                                              class_fields : Hash(String, Array(FieldInfo)),
                                              string_constants = Hash(String, String).new,
                                              local_string_constants = Hash(String, String).new,
                                              injected_annotations = Set(String).new,
                                              injected_types = Set(String).new) : Array(Param)
      params = collect_method_params(
        method, source, verb, parameter_format, class_fields, string_constants, local_string_constants, injected_annotations,
        injected_types
      )
      append_constraint_params(method, source, verb, params, string_constants, local_string_constants)
      params
    end

    # Just the `params=` / `headers=` constraints: the conditions that pick
    # this handler among others mapped to the same method + path.
    def extract_route_conditions_from_method(method : LibTreeSitter::TSNode,
                                             source : String,
                                             verb : String,
                                             string_constants = Hash(String, String).new,
                                             local_string_constants = Hash(String, String).new) : Array(Param)
      conditions = [] of Param
      append_constraint_params(method, source, verb, conditions, string_constants, local_string_constants, as_conditions: true)
      conditions
    end

    private EMPTY_REQUEST_CONSTANTS = Hash(String, String).new

    def extract_server_request_parameters_from_method(method : LibTreeSitter::TSNode,
                                                      source : String,
                                                      verb : String,
                                                      parameter_format : String?,
                                                      class_fields : Hash(String, Array(FieldInfo)),
                                                      constants = EMPTY_REQUEST_CONSTANTS,
                                                      locals = EMPTY_REQUEST_CONSTANTS) : Array(Param)
      params = [] of Param
      arguments = function_value_parameters(method)
      return params unless arguments
      bindings = Bindings.new
      TS.each_named_arg(arguments) do |param|
        next unless TS.node_type?(param, "parameter")
        id = TS.first_named_arg(param)
        next unless id && TS.node_type?(id, "simple_identifier")
        TS.each_named_arg(param) do |child|
          next unless TS.kotlin_node_type(child).in?("user_type", "nullable_type")
          bindings[TS.node_text(id, source)] = :server if simple_declared_type(child, source) == "ServerRequest"
        end
      end
      return params if bindings.empty?
      server_request_inputs(source, verb, parameter_format, class_fields, constants, locals, params) do |ctx|
        scan_request_body(method, bindings, ctx)
      end
    end

    # Recover the exact handler in the caller's still-live tree. A route
    # can outlive that tree, so it stores only a byte range.
    def extract_server_request_parameters_from_lambda(root : Node, span : Tuple(UInt32, UInt32), source : String,
                                                      verb : String, class_fields : Hash(String, Array(FieldInfo)),
                                                      constants = EMPTY_REQUEST_CONSTANTS, locals = EMPTY_REQUEST_CONSTANTS) : Array(Param)
      params = [] of Param
      body = LibTreeSitter.ts_node_named_descendant_for_byte_range(root, span[0], span[1])
      return params if LibTreeSitter.ts_node_is_null(body) || !TS.node_type?(body, "lambda_literal")
      server_request_inputs(source, verb, nil, class_fields, constants, locals, params) do |ctx|
        read_lambda(body, Bindings.new, ctx, 0, :server, false)
      end
    end

    private def server_request_inputs(source, verb, parameter_format, class_fields, constants, locals, params, &)
      bodies = [] of String if verb.upcase.in?("POST", "PUT", "PATCH")
      yield ReadContext.new(source, params, constants, locals, bodies)
      bodies.try &.each do |type_name|
        append_body_type_params(params, type_name, parameter_format, class_fields)
      end
      params
    end

    # Read `consumes = ["..."]` / `consumes = arrayOf("...")` off the
    # method's mapping annotation. Returns "form" / "json" / nil.
    def extract_consumes_from(root : LibTreeSitter::TSNode, source : String, class_name : String, method_name : String) : String?
      method = find_function(root, source, class_name, method_name)
      return unless method
      extract_consumes_from_method(method, source)
    end

    def extract_consumes_from_method(method : LibTreeSitter::TSNode, source : String) : String?
      ann = mapping_annotation_on(method, source)
      return unless ann
      args = annotation_args(ann)
      return unless args
      result : String? = nil
      Noir::TreeSitter.each_named_child(args) do |arg|
        next unless Noir::TreeSitter.kotlin_node_type(arg) == "value_argument"
        kind, key, value = classify_value_argument(arg, source)
        next unless kind == :keyword && key == "consumes"
        next unless value
        # Use the raw text so we catch both string literals
        # ("application/json") and constant references
        # (MediaType.APPLICATION_JSON_VALUE) in one pass — same
        # approach as the Java extractor.
        text = Noir::TreeSitter.node_text(value, source)
        if text.includes?("application/x-www-form-urlencoded") || text.includes?("APPLICATION_FORM_URLENCODED_VALUE")
          result = "form"
        elsif text.includes?("application/json") || text.includes?("APPLICATION_JSON_VALUE")
          result = "json"
        end
      end
      result
    end

    def extract_package_name(source : String) : String
      result = ""
      Noir::TreeSitter.parse_kotlin(source) do |root|
        result = extract_package_name_from(root, source)
      end
      result
    end

    def extract_package_name_from(root : LibTreeSitter::TSNode, source : String) : String
      Noir::TreeSitter.each_named_child(root) do |node|
        next unless Noir::TreeSitter.kotlin_node_type(node) == "package_header"
        Noir::TreeSitter.each_named_child(node) do |child|
          ty = Noir::TreeSitter.kotlin_node_type(child)
          if ty == "identifier" || ty == "simple_identifier"
            return Noir::TreeSitter.node_text(child, source)
          end
        end
      end
      ""
    end

    def extract_imports(source : String) : Array(ImportDecl)
      results = [] of ImportDecl
      Noir::TreeSitter.parse_kotlin(source) do |root|
        results = extract_imports_from(root, source)
      end
      results
    end

    def extract_imports_from(root : LibTreeSitter::TSNode, source : String) : Array(ImportDecl)
      results = [] of ImportDecl
      each_import_from(root, source) do |path, wildcard, _alias_name|
        results << ImportDecl.new(path, wildcard)
      end
      results
    end

    # Keep the local Kotlin spelling available to type lookups without
    # changing the language-neutral import graph.
    def each_import_from(root : LibTreeSitter::TSNode, source : String, &)
      Noir::TreeSitter.each_named_child(root) do |node|
        next unless Noir::TreeSitter.kotlin_node_type(node) == "import_list"
        Noir::TreeSitter.each_named_child(node) do |header|
          next unless Noir::TreeSitter.kotlin_node_type(header) == "import_header"
          path = ""
          wildcard = false
          alias_name = nil
          Noir::TreeSitter.each_named_child(header) do |child|
            case Noir::TreeSitter.kotlin_node_type(child)
            when "identifier", "simple_identifier"
              path = Noir::TreeSitter.node_text(child, source) if path.empty?
            when "wildcard_import"
              wildcard = true
            when "import_alias"
              if ident = Noir::TreeSitter.first_named_arg(child)
                alias_name = Noir::TreeSitter.node_text(ident, source)
              end
            end
          end
          yield path, wildcard, alias_name unless path.empty?
        end
      end
    end

    def index_functions_from(root : LibTreeSitter::TSNode, source : String) : Hash(String, LibTreeSitter::TSNode)
      result = Hash(String, LibTreeSitter::TSNode).new
      walk_class_containers(root) do |decl|
        class_name = type_identifier_text(decl, source)
        next if class_name.empty?
        body = class_body_of(decl)
        next unless body
        Noir::TreeSitter.each_named_child(body) do |member|
          next unless Noir::TreeSitter.kotlin_node_type(member) == "function_declaration"
          method_name = function_name(member, source)
          next if method_name.empty?
          key = "#{class_name}##{method_name}"
          # Overloads after the first keep their own `Class#name@row` entry.
          key = "#{key}@#{Noir::TreeSitter.node_start_row(member)}" if result.has_key?(key)
          result[key] = member
        end
      end
      index_orphan_functions_from(root, source, result)
      result
    end

    # ---- private helpers ----------------------------------------------

    private def index_orphan_functions_from(root : LibTreeSitter::TSNode,
                                            source : String,
                                            result : Hash(String, LibTreeSitter::TSNode))
      orphan_class : String? = nil
      Noir::TreeSitter.each_named_child(root) do |child|
        case Noir::TreeSitter.kotlin_node_type(child)
        when "class_declaration", "object_declaration", "interface_declaration"
          if class_body_of(child).nil? && !abstract_type?(child, source)
            class_name = type_identifier_text(child, source)
            orphan_class = class_name.empty? ? nil : class_name
          else
            orphan_class = nil
          end
        when "ERROR"
          if class_name = orphan_class
            collect_orphan_function_nodes(child, source, class_name, result)
          end
          orphan_class = nil
        when "prefix_expression"
          if class_name = split_constructor_class_name(child, source)
            collect_orphan_function_nodes(child, source, class_name, result)
          elsif infix = infix_class_expression(child, source)
            class_name = Noir::TreeSitter.node_text(LibTreeSitter.ts_node_named_child(infix, 1_u32), source)
            collect_orphan_function_nodes(LibTreeSitter.ts_node_named_child(infix, 2_u32), source, class_name, result)
          end
          orphan_class = nil
        when "annotation", "line_comment", "multiline_comment"
          # Constructor annotations may be parsed as a sibling between
          # the no-body class_declaration and the call_expression that
          # carries the class body (and so may a comment). Keep the orphan
          # class context alive, as `walk_classes` does.
        when "call_expression"
          if class_name = orphan_class
            collect_orphan_function_nodes(child, source, class_name, result)
          end
          orphan_class = nil
        else
          orphan_class = nil
        end
      end
    end

    private def split_constructor_class_name(node : LibTreeSitter::TSNode, source : String) : String?
      text = Noir::TreeSitter.node_text(node, source)
      return unless text.includes?(" constructor")
      return unless text.includes?(" fun ")
      return if text.match(/\babstract\s+class\b/)
      match = text.match(/\bclass\s+([A-Za-z_][A-Za-z0-9_]*)\b/)
      match.try &.[1]
    end

    private def collect_orphan_function_nodes(node : LibTreeSitter::TSNode,
                                              source : String,
                                              class_name : String,
                                              result : Hash(String, LibTreeSitter::TSNode))
      if Noir::TreeSitter.kotlin_node_type(node) == "function_declaration"
        method_name = function_name(node, source)
        result["#{class_name}##{method_name}"] ||= node unless method_name.empty?
        return
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        collect_orphan_function_nodes(child, source, class_name, result)
      end
    end

    private def walk_class_containers(node : LibTreeSitter::TSNode, &block : LibTreeSitter::TSNode ->)
      ty = Noir::TreeSitter.kotlin_node_type(node)
      if ty == "class_declaration" || ty == "object_declaration" || ty == "interface_declaration"
        block.call(node)
      end
      Noir::TreeSitter.each_named_child(node) do |child|
        walk_class_containers(child, &block)
      end
    end

    private def class_body_of(decl : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      count = LibTreeSitter.ts_node_named_child_count(decl)
      count.times do |i|
        child = LibTreeSitter.ts_node_named_child(decl, i.to_u32)
        return child if Noir::TreeSitter.kotlin_node_type(child) == "class_body"
      end
      nil
    end

    private def primary_constructor_of(decl : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      count = LibTreeSitter.ts_node_named_child_count(decl)
      count.times do |i|
        child = LibTreeSitter.ts_node_named_child(decl, i.to_u32)
        return child if Noir::TreeSitter.kotlin_node_type(child) == "primary_constructor"
      end
      nil
    end

    # Find the (class_name, method_name) `function_declaration` node.
    private def find_function(root : LibTreeSitter::TSNode,
                              source : String,
                              class_name : String,
                              method_name : String) : LibTreeSitter::TSNode?
      result : LibTreeSitter::TSNode? = nil
      walk_class_containers(root) do |decl|
        next if result
        next unless type_identifier_text(decl, source) == class_name
        body = class_body_of(decl)
        next unless body
        Noir::TreeSitter.each_named_child(body) do |member|
          next if result
          next unless Noir::TreeSitter.kotlin_node_type(member) == "function_declaration"
          fname = function_name(member, source)
          if fname == method_name
            result = member
          end
        end
      end
      result
    end

    private def function_name(func : LibTreeSitter::TSNode, source : String) : String
      count = LibTreeSitter.ts_node_named_child_count(func)
      count.times do |i|
        child = LibTreeSitter.ts_node_named_child(func, i.to_u32)
        if Noir::TreeSitter.kotlin_node_type(child) == "simple_identifier"
          return Noir::TreeSitter.node_text(child, source)
        end
      end
      ""
    end

    # Find the first method-level `@*Mapping` annotation. Used for
    # both `consumes=` and `params=`/`headers=` lookups.
    private def mapping_annotation_on(decl : LibTreeSitter::TSNode, source : String) : LibTreeSitter::TSNode?
      mods = find_modifiers(decl)
      return unless mods
      Noir::TreeSitter.each_named_child(mods) do |ann|
        next unless Noir::TreeSitter.kotlin_node_type(ann) == "annotation"
        Noir::TreeSitter.each_named_child(ann) do |child|
          ty = Noir::TreeSitter.kotlin_node_type(child)
          if ty == "user_type" || ty == "constructor_invocation"
            user_type_node = ty == "user_type" ? child : nil
            if ty == "constructor_invocation"
              Noir::TreeSitter.each_named_child(child) do |sub|
                user_type_node = sub if Noir::TreeSitter.kotlin_node_type(sub) == "user_type"
              end
            end
            next unless user_type_node
            name = simple_annotation_name(Noir::TreeSitter.node_text(user_type_node, source))
            return ann if name.ends_with?("Mapping")
          end
        end
      end
      nil
    end

    # An `annotation` node wraps either a `user_type` (no args) or a
    # `constructor_invocation` (with args). Return the `value_arguments`
    # node when present.
    private def annotation_args(ann : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_child(ann) do |child|
        next unless Noir::TreeSitter.kotlin_node_type(child) == "constructor_invocation"
        Noir::TreeSitter.each_named_child(child) do |sub|
          return sub if Noir::TreeSitter.kotlin_node_type(sub) == "value_arguments"
        end
      end
      nil
    end

    # Classify a `value_argument` node:
    #   * keyword:     `name = expr` — first identifier is the key,
    #                  remaining child is the value
    #   * positional:  bare expression — the only child is the value
    # Returns `{kind, key_or_empty, value_node_or_nil}`.
    private def classify_value_argument(arg : LibTreeSitter::TSNode, source : String) : Tuple(Symbol, String, LibTreeSitter::TSNode?)
      key = ""
      key_node : LibTreeSitter::TSNode? = nil
      value : LibTreeSitter::TSNode? = nil
      Noir::TreeSitter.each_named_arg(arg) do |child|
        case Noir::TreeSitter.kotlin_node_type(child)
        when "simple_identifier"
          if key_node
            value = child
          else
            key = Noir::TreeSitter.node_text(child, source)
            key_node = child
          end
        else
          value = child if value.nil?
        end
      end
      # A lone identifier is a positional constant (`@RequestHeader(TOKEN_HDR)`),
      # not a key with its value missing.
      return {:positional, "", key_node} if key_node && value.nil?
      {key_node ? :keyword : :positional, key, value}
    end

    # Collect every literal string value reachable from `node`,
    # whether bare, in a `collection_literal` (`["a","b"]`), or wrapped
    # in `arrayOf("a","b")`.
    private def string_values_in(node : LibTreeSitter::TSNode, source : String) : Array(String)
      sink = [] of String
      collect_string_values(node, source, sink, Hash(String, String).new, Hash(String, String).new)
      sink
    end

    private def string_values_in(node : LibTreeSitter::TSNode,
                                 source : String,
                                 string_constants : Hash(String, String),
                                 local_string_constants : Hash(String, String)) : Array(String)
      sink = [] of String
      collect_string_values(node, source, sink, string_constants, local_string_constants)
      sink
    end

    private def collect_string_values(node : LibTreeSitter::TSNode,
                                      source : String,
                                      sink : Array(String),
                                      string_constants : Hash(String, String),
                                      local_string_constants : Hash(String, String))
      case Noir::TreeSitter.kotlin_node_type(node)
      when "string_literal"
        text = decode_string_literal(node, source)
        sink << text unless text.empty?
      when "simple_identifier", "navigation_expression"
        if text = resolve_string_or_const(node, source, string_constants, local_string_constants)
          sink << text unless text.empty?
        end
      when "collection_literal"
        Noir::TreeSitter.each_named_child(node) do |elem|
          collect_string_values(elem, source, sink, string_constants, local_string_constants)
        end
      when "call_expression"
        Noir::TreeSitter.each_named_child(node) do |child|
          if Noir::TreeSitter.kotlin_node_type(child) == "call_suffix"
            Noir::TreeSitter.each_named_child(child) do |suf|
              next unless Noir::TreeSitter.kotlin_node_type(suf) == "value_arguments"
              Noir::TreeSitter.each_named_child(suf) do |va|
                next unless Noir::TreeSitter.kotlin_node_type(va) == "value_argument"
                Noir::TreeSitter.each_named_child(va) do |v|
                  collect_string_values(v, source, sink, string_constants, local_string_constants)
                end
              end
            end
          end
        end
      end
    end

    private def decode_string_literal(node : LibTreeSitter::TSNode, source : String) : String
      buf = String.build do |io|
        Noir::TreeSitter.each_named_child(node) do |child|
          if Noir::TreeSitter.kotlin_node_type(child) == "string_content"
            io << Noir::TreeSitter.kotlin_string_content(child, node, source)
          end
        end
      end
      buf
    end

    # ---- DTO field collection ----------------------------------------

    # `org.x.Sort?` -> `Sort`, `List<Item>` -> `List`.
    private def simple_declared_type(node : LibTreeSitter::TSNode, source : String) : String
      text = TS.node_text(node, source)
      text.partition('<').first.rchop('?').rpartition('.').last.strip
    end

    # `private` / `protected` / `internal` from a property's modifiers;
    # Kotlin's default is public. `has_setter` stays true for every field,
    # so binders that accept "public or settable" are unaffected.
    private def field_visibility(node : LibTreeSitter::TSNode, source : String) : String
      Noir::TreeSitter.each_named_child(node) do |child|
        next unless Noir::TreeSitter.kotlin_node_type(child) == "modifiers"
        Noir::TreeSitter.each_named_child(child) do |modifier|
          return Noir::TreeSitter.node_text(modifier, source) if Noir::TreeSitter.kotlin_node_type(modifier) == "visibility_modifier"
        end
      end
      "public"
    end

    private def collect_class_fields(decl : LibTreeSitter::TSNode, source : String) : Array(FieldInfo)
      fields = [] of FieldInfo
      class_name = type_identifier_text(decl, source)
      class_text = Noir::TreeSitter.node_text(decl, source)

      # 1. Primary constructor `class_parameter`s.
      if pc = primary_constructor_of(decl)
        Noir::TreeSitter.each_named_child(pc) do |param|
          next unless Noir::TreeSitter.kotlin_node_type(param) == "class_parameter"
          name = ""
          init = ""
          init_string = false
          type_name = ""
          Noir::TreeSitter.each_named_child(param) do |child|
            case Noir::TreeSitter.kotlin_node_type(child)
            when "simple_identifier"
              name = Noir::TreeSitter.node_text(child, source) if name.empty?
            when "string_literal"
              init = decode_string_literal(child, source)
              init_string = true
            when "user_type", "nullable_type"
              type_name = simple_declared_type(child, source)
            when "binding_pattern_kind",
                 "modifiers", "parameter_modifiers", "annotation"
              # type / val|var marker / property annotations — not a
              # default value. `modifiers` carries `@field:Email`-style
              # annotations whose source text would otherwise leak into
              # `init_value` (and surface as a bogus param default).
            else
              # default-value expressions (numbers, identifiers, etc.)
              # — stringify so the legacy "init_value" semantic stays
              init = Noir::TreeSitter.node_text(child, source) if init.empty?
            end
          end
          next if name.empty?
          fields << FieldInfo.new(
            name, field_visibility(param, source), true, init, null_validation_groups(param, source),
            server_managed_field?(param, source, name, init, class_name, class_text), validation_annotations(param, source),
            init_string, json_property_name(param, source), type_name
          )
        end
      end

      # 2. Class-body `property_declaration`s.
      if body = class_body_of(decl)
        # `@JsonAutoDetect(fieldVisibility = ANY)` on the class binds private
        # fields too; read only the class's own header, not nested classes.
        decl_start = LibTreeSitter.ts_node_start_byte(decl).to_i
        header = source.byte_slice(decl_start, LibTreeSitter.ts_node_start_byte(body).to_i - decl_start)
        auto_detect = header.matches?(JSON_AUTO_DETECT_RE)
        last_prop_name : String? = nil
        Noir::TreeSitter.each_named_child(body) do |member|
          case Noir::TreeSitter.kotlin_node_type(member)
          when "getter", "setter", "property_accessor"
            # A standalone accessor parsed as a sibling belongs to the
            # property just before it (`val isNew: Boolean\n  get() =
            # ...`) — that property is computed, not a backing field, so
            # drop it. Common on JPA base entities; without this it would
            # surface as a phantom param through the inheritance merge.
            if (lf = fields.last?) && last_prop_name && lf.name == last_prop_name
              fields.pop
            end
            last_prop_name = nil
          when "property_declaration"
            last_prop_name = nil
            # Inline accessor form (`val x get() = ...` on one line) keeps
            # the getter as a child of the property_declaration.
            next if property_has_accessor?(member)
            name = ""
            init = ""
            init_string = false
            type_name = ""
            Noir::TreeSitter.each_named_child(member) do |child|
              case Noir::TreeSitter.kotlin_node_type(child)
              when "variable_declaration"
                Noir::TreeSitter.each_named_child(child) do |sub|
                  case Noir::TreeSitter.kotlin_node_type(sub)
                  when "simple_identifier"
                    name = Noir::TreeSitter.node_text(sub, source) if name.empty?
                  when "user_type", "nullable_type"
                    type_name = simple_declared_type(sub, source)
                  end
                end
              when "simple_identifier"
                name = Noir::TreeSitter.node_text(child, source) if name.empty?
              when "string_literal"
                if init.empty?
                  init = decode_string_literal(child, source)
                  init_string = true
                end
              end
            end
            next if name.empty?
            # A `private` / `protected` body property has no accessor for
            # Jackson or Spring's binder to reach (`private val isSet =
            # mutableMapOf<...>()`), unless `@JsonProperty` marks it (named or
            # not) or the class opts its fields in with `@JsonAutoDetect`.
            visibility = field_visibility(member, source)
            wire_name = json_property_name(member, source)
            if (visibility == "private" || visibility == "protected") && !auto_detect && !json_property_annotated?(member, source)
              next
            end
            fields << FieldInfo.new(
              name, visibility, true, init, null_validation_groups(member, source),
              server_managed_field?(member, source, name, init, class_name, class_text), validation_annotations(member, source),
              init_string, wire_name, type_name
            )
            last_prop_name = name
          else
            last_prop_name = nil
          end
        end
      end

      fields
    end

    # `@JsonProperty("wire")`, including use-site targets (`@field:` /
    # `@get:` / `@param:`) and the `value = "wire"` form.
    JSON_PROPERTY_RE = /@(?:\w+:)?(?:\w+\.)*JsonProperty\s*\(\s*(?:value\s*=\s*)?"([^"]+)"/

    JSON_PROPERTY_ANNOTATION_RE = /@(?:\w+:)?(?:\w+\.)*JsonProperty\b/
    JSON_AUTO_DETECT_RE         = /@(?:\w+\.)*JsonAutoDetect\b/

    private def json_property_annotated?(decl : LibTreeSitter::TSNode, source : String) : Bool
      Noir::TreeSitter.each_named_child(decl) do |child|
        case Noir::TreeSitter.kotlin_node_type(child)
        when "modifiers", "annotation"
          return true if Noir::TreeSitter.node_text(child, source).matches?(JSON_PROPERTY_ANNOTATION_RE)
        end
      end
      false
    end

    private def json_property_name(decl : LibTreeSitter::TSNode, source : String) : String?
      Noir::TreeSitter.each_named_child(decl) do |child|
        case Noir::TreeSitter.kotlin_node_type(child)
        when "modifiers", "parameter_modifiers", "annotation"
          if match = Noir::TreeSitter.node_text(child, source).match(JSON_PROPERTY_RE)
            return match[1]
          end
        end
      end
      nil
    end

    # True when a `property_declaration` carries a custom getter/setter or
    # a delegate (`by lazy { ... }`) — i.e. a computed property with no
    # backing field, which must not be treated as a bindable request field.
    private def property_has_accessor?(member : LibTreeSitter::TSNode) : Bool
      Noir::TreeSitter.each_named_child(member) do |child|
        ty = Noir::TreeSitter.kotlin_node_type(child)
        return true if ty == "getter" || ty == "setter" || ty == "property_accessor" || ty == "property_delegate"
      end
      false
    end

    private def null_validation_groups(node : LibTreeSitter::TSNode, source : String) : Array(String)
      text = Noir::TreeSitter.node_text(node, source)
      groups = [] of String

      text.scan(/@field:Null\s*\([^)]*groups\s*=\s*\[([^\]]+)\]/m) do |match|
        collect_validation_group_names(match[1], groups)
      end
      text.scan(/@field:Null\s*\([^)]*groups\s*=\s*([A-Za-z_][A-Za-z0-9_.]*)\s*::\s*class/m) do |match|
        add_validation_group_name(groups, match[1])
      end

      groups.uniq
    end

    private def validation_annotations(node : LibTreeSitter::TSNode, source : String) : Array(String)
      validation_annotations(Noir::TreeSitter.node_text(node, source))
    end

    private def validation_annotations(text : String) : Array(String)
      annotations = [] of String

      text.scan(/@(?:field:|get:|set:)?(?:[A-Za-z_][A-Za-z0-9_]*\.)*(NotBlank|NotEmpty|NotNull|Email|Size|Pattern|Min|Max|Positive|PositiveOrZero|Negative|NegativeOrZero|Past|PastOrPresent|Future|FutureOrPresent)\b/) do |match|
        annotations << "@#{match[1]}"
      end

      annotations.uniq
    end

    private def server_managed_field?(node : LibTreeSitter::TSNode,
                                      source : String,
                                      name : String,
                                      init : String,
                                      class_name : String,
                                      class_text : String) : Bool
      text = Noir::TreeSitter.node_text(node, source)
      return true if text.match(/@(?:field:|get:|set:)?(?:[A-Za-z_][A-Za-z0-9_]*\.)*(?:Id|GeneratedValue|CreatedDate|LastModifiedDate|ReadOnlyProperty|JsonIgnore)\b/)
      return true if nullable_default_id_field?(name, text, init) && class_text.matches?(PERSISTED_TYPE_RE)
      return true if nullable_validated_dto_id_field?(name, text, class_name, class_text)

      audit_field?(name) && (init == "null" || !!text.match(/=\s*null\b/))
    end

    # Spring Data JDBC/R2DBC/Mongo take a property named `id` as the
    # identifier without `@Id`, but only on a persisted type. On a plain
    # request DTO or query filter, `val id: Long? = null` is client input.
    PERSISTED_TYPE_RE = /@(?:[A-Za-z_][A-Za-z0-9_]*\.)*(?:Table|Entity|Document|Node)\b/

    private def nullable_default_id_field?(name : String, text : String, init : String) : Bool
      name == "id" && (init == "null" || !!text.match(/=\s*null\b/)) &&
        !!text.match(/\b(?:val|var)\s+id\s*:\s*[^=]+?\?\s*=\s*null\b/)
    end

    private def nullable_validated_dto_id_field?(name : String, text : String, class_name : String, class_text : String) : Bool
      return false unless name == "id"
      return false unless class_name.ends_with?("Dto") || class_name.ends_with?("DTO")
      return false unless text.match(/\b(?:val|var)\s+id\s*:\s*[^=]+?\?/)
      return false unless validation_annotations(text).empty?

      !validation_annotations(class_text).empty?
    end

    private def audit_field?(name : String) : Bool
      {"createdAt", "updatedAt", "deletedAt"}.includes?(name)
    end

    private def active_validation_groups(modifiers : LibTreeSitter::TSNode?, source : String) : Array(String)
      return [] of String unless modifiers

      groups = [] of String
      Noir::TreeSitter.node_text(modifiers, source).scan(/@(?:field:)?Validated\s*\(\s*([^)]+)\)/m) do |match|
        collect_validation_group_names(match[1], groups)
      end
      groups.uniq
    end

    private def collect_validation_group_names(text : String, groups : Array(String))
      text.scan(/([A-Za-z_][A-Za-z0-9_.]*)\s*::\s*class/) do |match|
        add_validation_group_name(groups, match[1])
      end
    end

    private def add_validation_group_name(groups : Array(String), raw_name : String)
      name = raw_name.split('.').last
      return if name.empty? || groups.includes?(name)
      groups << name
    end

    # ---- formal parameter walk ---------------------------------------

    private def collect_method_params(method : LibTreeSitter::TSNode,
                                      source : String,
                                      verb : String,
                                      parameter_format : String?,
                                      class_fields : Hash(String, Array(FieldInfo)),
                                      string_constants : Hash(String, String),
                                      local_string_constants : Hash(String, String),
                                      injected_annotations = Set(String).new,
                                      injected_types = Set(String).new) : Array(Param)
      params = [] of Param
      fparams = function_value_parameters(method)
      return params unless fparams

      current_format = parameter_format
      bindings = nil.as(Bindings?)
      pending_modifiers : LibTreeSitter::TSNode? = nil

      Noir::TreeSitter.each_named_child(fparams) do |child|
        case Noir::TreeSitter.kotlin_node_type(child)
        when "parameter_modifiers"
          pending_modifiers = child
        when "parameter"
          current_format = emit_param_for(
            child, pending_modifiers, source, verb, current_format, parameter_format, class_fields, params,
            string_constants, local_string_constants, injected_annotations, injected_types
          ) do |name, kind|
            (bindings ||= Bindings.new)[name] = kind
          end
          pending_modifiers = nil
        end
      end
      if receivers = bindings
        scan_request_body(method, receivers, ReadContext.new(source, params, string_constants, local_string_constants))
      end
      # A JSON body and a form body cannot share one request: a value Spring
      # binds implicitly next to a JSON `@RequestBody` (`create(type: String,
      # @RequestBody req: Ev)`) can only arrive on the query string.
      if params.any? { |param| param.param_type == "json" }
        params.map! do |param|
          param.param_type = "query" if param.param_type == "form"
          param
        end
      end
      params
    end

    private def function_value_parameters(method : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      count = LibTreeSitter.ts_node_named_child_count(method)
      count.times do |i|
        child = LibTreeSitter.ts_node_named_child(method, i.to_u32)
        return child if Noir::TreeSitter.kotlin_node_type(child) == "function_value_parameters"
      end
      nil
    end

    private def emit_param_for(param : LibTreeSitter::TSNode,
                               modifiers : LibTreeSitter::TSNode?,
                               source : String,
                               verb : String,
                               parameter_format : String?,
                               method_format : String?,
                               class_fields : Hash(String, Array(FieldInfo)),
                               sink : Array(Param),
                               string_constants : Hash(String, String),
                               local_string_constants : Hash(String, String),
                               injected_annotations : Set(String),
                               injected_types : Set(String),
                               & : String, Symbol ->) : String?
      arg_name = ""
      type_name = ""
      type_text = ""
      Noir::TreeSitter.each_named_child(param) do |child|
        case Noir::TreeSitter.kotlin_node_type(child)
        when "simple_identifier"
          arg_name = Noir::TreeSitter.node_text(child, source) if arg_name.empty?
        when "user_type", "nullable_type", "type_identifier"
          # Get the leaf type_identifier name for primitive lookup /
          # DTO key. `nullable_type` wraps a `user_type`; `user_type`
          # wraps a `type_identifier`.
          if type_name.empty?
            type_text = TS.node_text(child, source)
            type_name = declared_parameter_type(child, source, type_text, class_fields)
          end
        end
      end
      return parameter_format if arg_name.empty?

      ann_kind = nil
      ann_node : LibTreeSitter::TSNode? = nil
      injected_param = false
      model_attribute = false
      qualifier = nil
      if modifiers
        Noir::TreeSitter.each_named_child(modifiers) do |ann|
          next unless Noir::TreeSitter.kotlin_node_type(ann) == "annotation"
          name = annotation_simple_name(ann, source)
          injected_param = true if INJECTED_PARAM_ANNOTATIONS.includes?(name) || injected_annotations.includes?(name)
          model_attribute = true if name == "ModelAttribute"
          case name
          when "Qualifier"
            if (qualifier_args = annotation_args(ann)) && (arg = TS.first_named_arg(qualifier_args))
              _, _, value = classify_value_argument(arg, source)
              qualifier = wire_value(value, source, string_constants, local_string_constants) if value
            end
          when "RequestPart"
            ann_kind = :part
            ann_node = ann
            break
          when "PathVariable", "DestinationVariable"
            ann_kind = :path
            ann_node = ann
            break
          when "RequestBody", "Payload"
            ann_kind = :body
            ann_node = ann
            break
          when "RequestParam"
            ann_kind = :query
            ann_node = ann
            break
          when "RequestHeader", "Header", "Headers"
            ann_kind = :header
            ann_node = ann
            break
          when "CookieValue"
            ann_kind = :cookie
            ann_node = ann
            break
          end
        end
      end

      # @PathVariable is carried by the URL, not emitted as a param.
      return parameter_format if ann_kind == :path
      # `HttpEntity<T>` / `RequestEntity<T>` hand the handler the body as T.
      ann_kind = :body if ann_kind.nil? && ENTITY_BODY_TYPES.includes?(type_name) && !class_fields.has_key?(type_name)

      # A Spring argument-resolver parameter (@AuthenticationPrincipal, a
      # custom @CurrentUser meta-annotation, …) with no request-binding
      # annotation is server-supplied, not client input — drop it before
      # the implicit-binding path can expand its (often DTO-typed) fields
      # into phantom params.
      return parameter_format if ann_kind.nil? && injected_param
      # A resolver keyed on the parameter's type supplies it too, unless
      # `@ModelAttribute`, whose resolver runs first, claims it.
      return parameter_format if ann_kind.nil? && !model_attribute && injected_types.includes?(type_name.rpartition('.').last)

      # Inputs read through the request object, and a `Pageable`'s query
      # values; neither passes a format on to the next argument.
      if ann_kind.nil? && !class_fields.has_key?(type_name)
        if REQUEST_TYPES.includes?(type_name)
          form = method_format == "form" || (method_format.nil? && verb == "POST")
          yield arg_name, form ? :servlet_form : :servlet_query
          return parameter_format
        elsif type_name.in?("Pageable", "Sort")
          prefix = qualifier.presence.try { |value| "#{value}_" } || ""
          PAGEABLE_PARAMS.each do |name|
            next if type_name == "Sort" && name != "sort"
            sink << Param.new(prefix + name, "", "query")
          end
          return parameter_format
        end
      end

      effective_format = parameter_format
      # A carried-over "header"/"cookie" describes how the *previous*
      # parameter was bound, not this un-annotated one — recompute the
      # verb default below instead of mislabeling it.
      if ann_kind.nil? && (effective_format == "header" || effective_format == "cookie")
        effective_format = nil
      end
      multipart = ann_kind == :part || (ann_kind.in?(nil, :query) && multipart_type?(type_text, class_fields))
      case ann_kind
      when :part
        effective_format = "form"
      when :body
        # Map and JsonNode describe the whole JSON document, not a wire
        # field named after the Kotlin variable.
        return parameter_format if type_name.in?("Map", "MutableMap", "JsonNode")
        # @RequestBody is JSON unless an explicit `consumes` already pinned
        # the format (e.g. form-urlencoded). Only the method-level format
        # counts: the carry-over from a preceding @RequestParam/@RequestHeader/
        # @CookieValue or un-annotated POST argument says nothing about the
        # body's media type.
        effective_format = method_format || "json"
      when :query
        effective_format = method_format == "form" ? "form" : "query"
      when :header
        effective_format = "header"
      when :cookie
        effective_format = "cookie"
      end

      if effective_format.nil?
        # No parameter annotation and no `consumes` hint. Spring still
        # binds a scalar (or a command object) from request values — query
        # string on GET/…, form body on POST. Framework resolver types
        # (Model, Pageable, BindingResult, …) aren't bindable and must not
        # surface. Applying the verb default here — rather than seeding the
        # whole method — lets an explicit @RequestBody on the same POST
        # resolve to json instead of being dragged to form.
        bindable = multipart || simple_bindable_param?(type_name) || class_fields.has_key?(type_name)
        return parameter_format unless bindable
        effective_format = verb == "POST" ? "form" : "query"
      end

      # A body wrapped in a collection or a reactive type binds its element.
      if ann_kind == :body && BODY_WRAPPER_TYPES.includes?(type_name) && !class_fields.has_key?(type_name) &&
         (element = type_text.match(SINGLE_TYPE_ARGUMENT).try(&.[1])) && class_fields.has_key?(element)
        type_name = element
      end

      # A multipart file is a body part even when `@RequestParam` names it;
      # the next parameter still inherits the format it would have.
      carry_format = effective_format
      effective_format = "form" if multipart

      default_value : String? = nil
      parameter_name = arg_name.strip('`')
      named = false

      if ann_node && (args = annotation_args(ann_node))
        Noir::TreeSitter.each_named_child(args) do |arg|
          next unless Noir::TreeSitter.kotlin_node_type(arg) == "value_argument"
          kind, key, value = classify_value_argument(arg, source)
          next unless value
          if kind == :positional || key == "value" || key == "name"
            # An unresolved constant names nothing on the wire; keep the
            # argument name rather than emitting the identifier text.
            if (resolved = wire_value(value, source, string_constants, local_string_constants)) && !resolved.empty?
              parameter_name = resolved
              named = true
            end
          else
            case key
            when "defaultValue"
              default_value = wire_value(value, source, string_constants, local_string_constants)
            end
          end
        end
      end

      # Unnamed maps collect all values. With an explicit name Spring
      # resolves a single parameter through its conversion service.
      if !named && ann_kind == :query && PARAM_MAP_TYPES.includes?(type_name)
        yield arg_name, effective_format == "form" ? :form : :query
      elsif ann_kind == :header && HEADER_MAP_TYPES.includes?(type_name)
        yield arg_name, :header
        return parameter_format
      elsif multipart || ann_kind.in?(:query, :header, :cookie)
        sink << Param.new(parameter_name, default_value || "", effective_format)
      else
        # @RequestBody or an un-annotated command object: a scalar emits
        # by name, a known DTO fans out to its fields. Body JSON binds
        # every field (Jackson reflection); form/model binding keeps the
        # public-or-setter gate.
        if simple_bindable_param?(type_name)
          sink << Param.new(parameter_name, default_value || "", effective_format)
        elsif fields = class_fields[type_name]?
          json_body = effective_format == "json"
          validation_groups = active_validation_groups(modifiers, source)
          fields.each do |field|
            next if field.server_managed?
            next if json_body && field.json_ignored?
            next if field.null_for_any_group?(validation_groups)
            next unless json_body || field.access_modifier == "public" || field.has_setter?
            next if !json_body && JvmTsHelpers::PAGING_TYPES.includes?(field.type_name)
            # `default_value` is an annotation-supplied value
            # (`@RequestParam(defaultValue = "all")`) and is already literal.
            # A field initialiser only becomes a value when it is one —
            # `var addedAt: LocalDateTime = LocalDateTime.now()` was
            # publishing `{"addedAt":"LocalDateTime.now()"}`. See
            # `FieldInfo#literal_default` for why `init_value` alone is not
            # enough to decide that.
            expanded_default = default_value || field.literal_default
            sink << param_from_field(field, expanded_default, effective_format)
          end
        elsif ann_kind == :body
          # A body that is no known DTO (`List<Long>`, `ByteArray`, a
          # library type) is still one request input.
          sink << Param.new(parameter_name, default_value || "", effective_format)
        end
      end

      # Carry the format to subsequent un-annotated params (Spring's
      # implicit binding makes a trailing `page: Int` share the prior
      # `@RequestParam`'s query format). A `@RequestBody`'s json is NOT a
      # method-wide default, though — propagating it would drag a sibling
      # command object into json, so a body param leaves the carry
      # untouched (returns the incoming carry-over).
      ann_kind.in?(:body, :part) ? parameter_format : carry_format
    end

    ENTITY_BODY_TYPES    = Set{"HttpEntity", "RequestEntity"}
    BODY_WRAPPER_TYPES   = Set{"List", "MutableList", "Set", "MutableSet", "Collection", "Iterable", "Array", "Mono", "Flux", "Flow", "Optional"} | ENTITY_BODY_TYPES
    SINGLE_TYPE_ARGUMENT = /<\s*(?:[\w.]+\.)?(\w+)\s*\??\s*>\s*\??\z/
    # `get` also stands for the index form `map["key"]`.
    MAP_ACCESSORS   = {"get", "getFirst", "getOrDefault", "containsKey", "getValue", "getValuesAsList"}
    PAGEABLE_PARAMS = {"page", "size", "sort"}

    REQUEST_TYPES   = Set{"HttpServletRequest", "ServletRequest", "MultipartHttpServletRequest", "WebRequest", "NativeWebRequest"}
    PARAM_MAP_TYPES = Set{"Map", "MutableMap", "MultiValueMap"}

    # The common unqualified type needs neither a segments array nor
    # construction of every dotted suffix.
    private def declared_parameter_type(node, source, type_text, class_fields)
      unless type_text.includes?('.') || type_text.includes?('/') || type_text.includes?('`')
        return type_text.partition('<').first.rchop('?').strip
      end
      if TS.node_type?(node, "nullable_type")
        node = TS.first_named_arg(node) || node
      end
      if TS.node_type?(node, "type_identifier")
        return TS.node_text(node, source)
      end
      segments = type_segments(node, source)
      return "" if segments.empty?
      (segments.size - 1).times do |i|
        key = segments[i..].join('.')
        return key if class_fields.has_key?(key)
      end
      segments.last
    end

    # `Outer.Inner?` -> `["Outer", "Inner"]`: the dotted segments of a
    # declared type, not descending into its type arguments.
    private def type_segments(node : LibTreeSitter::TSNode, source : String) : Array(String)
      if Noir::TreeSitter.kotlin_node_type(node) == "nullable_type"
        node = Noir::TreeSitter.first_named_child(node) || node
      end
      segments = [] of String
      Noir::TreeSitter.each_named_child(node) do |child|
        segments << Noir::TreeSitter.node_text(child, source) if Noir::TreeSitter.kotlin_node_type(child) == "type_identifier"
      end
      segments
    end

    # Types Spring fills from a multipart part: `MultipartFile`, servlet
    # `Part`, a collection or array of them. Mirrors the Java extractor. A
    # bare `Part` is the servlet one only when the project declares no DTO of
    # that name (`data class Part(val name: String)` in a parts catalog).
    MULTIPART_COLLECTION = /\A(?:(?:List|MutableList|Set|Collection|Array)\s*<\s*)?(.+?)\s*>?\s*\??\z/
    MULTIPART_FILE       = /\A(?:[\w.]+\.)?MultipartFile\z/
    SERVLET_PART         = /\A(?:jakarta|javax)\.servlet\.http\.Part\z/

    private def multipart_type?(type_text : String, class_fields : Hash(String, Array(FieldInfo))) : Bool
      return false unless type_text.includes?("MultipartFile") || type_text.includes?("Part")
      return false unless element = type_text.match(MULTIPART_COLLECTION).try(&.[1])
      return true if element.matches?(MULTIPART_FILE) || element.matches?(SERVLET_PART)
      element == "Part" && !class_fields.has_key?("Part")
    end

    # True when `type_name` is a scalar Spring binds from a single
    # request value. `type_name` is the leaf type identifier resolved by
    # `leaf_type_name`, so a `List<Long>` parameter already reduces to
    # `List` here — collection element types are handled at the call
    # site (annotated request params emit by name regardless of type).
    private def simple_bindable_param?(type_name : String) : Bool
      PRIMITIVE_TYPES.includes?(type_name.downcase)
    end

    private def add_type_name(names : Array(String), raw_name : String)
      name = raw_name.split('.').last
      return if name.empty? || names.includes?(name)
      names << name
    end

    private def append_body_type_params(params : Array(Param),
                                        type_name : String,
                                        parameter_format : String?,
                                        class_fields : Hash(String, Array(FieldInfo)))
      format = parameter_format || "json"
      if fields = class_fields[type_name]?
        fields.each do |field|
          next if field.server_managed?
          next if format == "json" && field.json_ignored?
          # `literal_default`, not `init_value`: this inferred-body path
          # (`req.awaitBody<Post>()`) fed the raw initialiser straight into
          # `Param#value`, so it published `{"addedAt":"LocalDateTime.now()"}`
          # while the annotated `@RequestBody` path above did not.
          push_unique_param(params, param_from_field(field, field.literal_default, format))
        end
      elsif simple_bindable_param?(type_name)
        push_unique_param(params, Param.new("body", "", format))
      end
    end

    private def param_from_field(field : FieldInfo, value : String, param_type : String) : Param
      param = Param.new(field.name_for(param_type), value, param_type)
      unless field.validation_annotations.empty?
        param.add_tag(Tag.new(
          "input-validation",
          "Bean Validation constraints: #{field.validation_annotations.join(", ")}",
          "kotlin_spring_validation_analyzer"
        ))
      end
      param
    end

    private def push_unique_param(params : Array(Param), param : Param)
      return if params.any? { |existing| existing.name == param.name && existing.param_type == param.param_type }
      params << param
    end

    private def annotation_simple_name(ann : LibTreeSitter::TSNode, source : String) : String
      Noir::TreeSitter.each_named_child(ann) do |child|
        case Noir::TreeSitter.kotlin_node_type(child)
        when "user_type"
          return simple_annotation_name(Noir::TreeSitter.node_text(child, source))
        when "constructor_invocation"
          Noir::TreeSitter.each_named_child(child) do |sub|
            if Noir::TreeSitter.kotlin_node_type(sub) == "user_type"
              return simple_annotation_name(Noir::TreeSitter.node_text(sub, source))
            end
          end
        end
      end
      ""
    end

    # `value = "x"` literal, local/shared Kotlin constants, or
    # `value = HttpHeaders.X_FOO` constants. Nil for a constant that
    # resolves to nothing — its identifier text is not a wire name.
    private def resolve_string_or_const(value : LibTreeSitter::TSNode,
                                        source : String,
                                        string_constants : Hash(String, String),
                                        local_string_constants : Hash(String, String)) : String?
      case Noir::TreeSitter.kotlin_node_type(value)
      when "string_literal"
        decode_string_literal(value, source)
      when "simple_identifier"
        name = Noir::TreeSitter.node_text(value, source)
        KotlinStringLiteral.render(local_string_constants[name]? || string_constants[name]?)
      when "navigation_expression"
        text = Noir::TreeSitter.node_text(value, source)
        KotlinStringLiteral.render(local_string_constants[text]? || string_constants[text]?) ||
          (normalise_http_header_constant(text) if text.starts_with?("HttpHeaders."))
      else
        Noir::TreeSitter.node_text(value, source)
      end
    end

    # Names and defaults must resolve in full. Do not publish a fragment
    # of a template, a dynamic expression or an argument label as a key.
    private def wire_value(node : Node, source : String, constants : Hash(String, String), locals : Hash(String, String), depth = 0, bindings : Bindings? = nil) : String?
      return if depth > JvmTsHelpers::KOTLIN_EXPRESSION_DEPTH
      case TS.kotlin_node_type(node)
      when "string_literal"
        if LibTreeSitter.ts_node_named_child_count(node) == 1 && (part = TS.first_named_arg(node))
          return TS.kotlin_string_content(part, node, source) if TS.node_type?(part, "string_content")
          return
        end
        String.build do |io|
          TS.each_named_arg(node) do |fragment|
            return unless TS.node_type?(fragment, "string_content")
            io << TS.kotlin_string_content(fragment, node, source)
          end
        end
      when "simple_identifier"
        # Bare handler keys must be in scope. A project-wide name alone
        # cannot prove which value a runtime expression reads.
        if bindings
          key = TS.node_text(node, source)
          return if bindings.has_key?(key)
          KotlinStringLiteral.render(locals[key]?)
        else
          resolve_string_or_const(node, source, constants, locals)
        end
      when "navigation_expression"
        resolve_string_or_const(node, source, constants, locals)
      when "parenthesized_expression"
        if child = TS.first_named_arg(node)
          wire_value(child, source, constants, locals, depth + 1, bindings)
        end
      when "additive_expression"
        return unless JvmTsHelpers.kotlin_string_addition?(node)
        value = String::Builder.new
        TS.each_named_arg(node) do |child|
          part = wire_value(child, source, constants, locals, depth + 1, bindings)
          return unless part
          return if value.bytesize + part.bytesize > JvmTsHelpers::KOTLIN_EXPRESSION_SIZE
          value << part
        end
        value.to_s
      end
    end

    private def normalise_http_header_constant(raw : String) : String
      return raw unless raw.starts_with?("HttpHeaders.")
      header_key = raw["HttpHeaders.".size..]
      normalised = header_key.split('_').map(&.capitalize).join('-')
      HTTP_HEADER_SPECIAL_CASES[normalised]? || normalised
    end

    # ---- params= / headers= constraint synthesis ---------------------

    # For each `"name=value"` entry in the method's mapping
    # `params = [...]` argument, append a `Param`. Same for
    # `headers = [...]`. Mirrors the legacy analyzer's behaviour;
    # synthesised params append after the formal-parameter sweep.
    private def append_constraint_params(method : LibTreeSitter::TSNode,
                                         source : String,
                                         verb : String,
                                         sink : Array(Param),
                                         string_constants : Hash(String, String),
                                         local_string_constants : Hash(String, String),
                                         as_conditions : Bool = false)
      ann = mapping_annotation_on(method, source)
      return unless ann
      args = annotation_args(ann)
      return unless args

      Noir::TreeSitter.each_named_child(args) do |arg|
        next unless Noir::TreeSitter.kotlin_node_type(arg) == "value_argument"
        kind, key, value = classify_value_argument(arg, source)
        next unless kind == :keyword && value
        case key
        when "params"
          # Spring `params=` is a routing constraint. Use the verb's
          # natural format (GET/HEAD/OPTIONS → query, otherwise form)
          # — matches legacy single-verb behaviour. Multi-verb
          # `@RequestMapping(method = [GET, POST])` callers should
          # supply `verb` of the first method so all expansions share
          # one format (mirrors the legacy `||=` quirk).
          format = QUERY_VERB_PARAMS.includes?(verb.upcase) ? "query" : "form"
          string_values_in(value, source, string_constants, local_string_constants).each do |raw|
            next unless pair = as_conditions ? condition_constraint(raw) : split_constraint(raw)
            name, default = pair
            # Already bound by a `@RequestParam` of the same name.
            next if name.empty? || sink.any? { |param| param.name == name }
            sink << Param.new(name, default, format)
          end
        when "headers"
          string_values_in(value, source, string_constants, local_string_constants).each do |raw|
            next unless pair = as_conditions ? condition_constraint(raw) : split_constraint(raw)
            name, default = pair
            next if name.empty?
            sink << Param.new(name, default, "header")
          end
        end
      end
    end

    # A route condition's identity. Spring keeps `!name`, `name=` (present and
    # empty) and `name!=value` apart from `name` (present), so they key as
    # written; `split_constraint` folds them into what a request would send.
    private def condition_constraint(raw : String) : Tuple(String, String)?
      return {raw, ""} if raw.starts_with?('!') || raw.ends_with?('=') || raw.includes?("!=")
      split_constraint(raw)
    end

    # `"name=value"` → `{"name", "value"}`. `"name"` and `"name!=value"`
    # → `{"name", ""}`. A negated `"!name"` demands the input's absence,
    # so it names nothing to send: nil (matches Java `request_params`).
    private def split_constraint(raw : String) : Tuple(String, String)?
      return if raw.starts_with?('!')
      idx = raw.index('=')
      return {raw, ""} if idx.nil?
      return {raw[0, idx - 1], ""} if idx > 0 && raw[idx - 1] == '!'
      {raw[0, idx], raw[(idx + 1)..]}
    end
  end

  # Cross-file Kotlin DTO index. Mirrors `TreeSitterJavaDtoIndex`:
  # current file + same-directory siblings + imported files, all
  # parsed via tree-sitter, results memoised across the analyzer's
  # per-file loop.
  class TreeSitterKotlinDtoIndex
    alias Index = Hash(String, Array(TreeSitterKotlinParameterExtractor::FieldInfo))

    # Process-wide shared cache, mirroring `TreeSitterJavaDtoIndex`.
    # See that class for the rationale; the same applies for
    # Kotlin Spring + Ktor + http4k analyzers running concurrently
    # on the same codebase.
    @@shared_cache = Hash(String, Index).new
    # Per-file `class -> superclass simple name` map, cached alongside
    # the field index so a DTO file is parsed once for both. Drives the
    # cross-file inheritance merge below (mirrors TreeSitterJavaDtoIndex).
    @@shared_super_cache = Hash(String, Hash(String, String)).new
    @@shared_cache_mutex = Mutex.new
    # `{fields, supers, origin}` merged over a package's files, or over the
    # files of one on-demand import.
    alias Layer = {Index, Hash(String, String), Hash(String, String)}
    @@package_layers = Hash(String, Layer).new

    # Path-keyed, so it must not survive into a second scan in the same
    # process. See the twin registration in `TreeSitterJavaDtoIndex` for the
    # failure this prevents.
    Noir::ExtractionResultCache.register_clearer { clear_cache! }

    # Backstop against pathological supertype graphs — far above any real
    # DTO hierarchy depth/fan-out.
    MAX_INHERITANCE_RESOLUTIONS = 512

    def self.clear_cache!
      @@shared_cache_mutex.synchronize do
        @@shared_cache.clear
        @@shared_super_cache.clear
        @@package_layers.clear
      end
    end

    def initialize
    end

    # The returned index and its field arrays are read-only to callers.
    def build_for(path : String, content : String) : Index
      Noir::TreeSitter.parse_kotlin(content) do |root|
        return build_for_with_root(path, content, root)
      end
      Index.new
    end

    # Variant taking a pre-parsed root so the Kotlin Spring analyzer can
    # share the parse across the route + parameter walks. Sibling files
    # still parse independently — but go through the process-wide cache
    # so concurrent analyzers don't double-up.
    def build_for_with_root(path : String, content : String, root : LibTreeSitter::TSNode) : Index
      package_name = TreeSitterKotlinParameterExtractor.extract_package_name_from(root, content)
      imports = TreeSitterKotlinParameterExtractor.extract_imports_from(root, content)

      # Seed the shared caches for the current file from the already-parsed
      # root so this and any concurrent analyzer's loop reuses it.
      current_fields, current_supers = cached_file(path) || begin
        fields = TreeSitterKotlinParameterExtractor.extract_class_fields_from(root, content)
        supers = TreeSitterKotlinParameterExtractor.extract_class_supertypes_from(root, content)
        cache_file(path, fields, supers)
      end

      # `supers[class] = superclass simple name`; `origin[class] = the
      # file that defined it` — the latter lets the inheritance pass
      # resolve a superclass through the SUBCLASS's imports (Owner imports
      # `model.Person` even though the controller that pulled Owner in
      # never mentions the `model` package).
      #
      # The same first-wins merge over the same files as walking
      # `related_files` (the file itself, its package, its imports), with the
      # package and each on-demand import merged once instead of once per
      # controller.
      package_dir = File.dirname(path)
      package_fields, package_supers, package_origins = package_layer(package_dir)
      if current_supers.empty? && package_supers.empty? &&
         package_covers_file?(path, current_fields, package_origins) &&
         !source_imports?(path, package_name, imports)
        return package_fields
      end

      result = package_fields.dup
      supers = package_supers.dup
      origin = package_origins.dup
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
          Noir::ImportGraph.import_files(path, package_name, [imp], "kt") do |file|
            fields, file_supers = load_file(file)
            absorb!(result, supers, origin, fields, file_supers, file)
          end
        end
      end

      # The lookup walks every visible class once per controller.
      resolve_inheritance!(result, supers, origin, package_dir)
      result
    end

    # The shared package-wide merge, built on first use per directory.
    private def package_layer(dir : String) : Layer
      merged_layer(dir) do |visit|
        Noir::ImportGraph.package_files(dir, "kt") { |file| visit.call(file) }
      end
    end

    # A local declaration always wins over a same-named sibling. Reuse the
    # package only when it already gives each own declaration precedence.
    private def package_covers_file?(path : String, own_fields : Index, origins : Hash(String, String)) : Bool
      own_fields.each_key.all? { |name| origins[name]? == path }
    end

    # Most imports refer to the standard library or external dependencies.
    # Only imports that resolve to source can change the DTO lookup.
    private def source_imports?(path : String, package_name : String, imports : Array(ImportGraph::ImportRef)) : Bool
      Noir::ImportGraph.import_files(path, package_name, imports, "kt") { return true }
      false
    end

    # The merge of the files one on-demand import resolves to, shared by
    # every file that resolves it from the same source root.
    private def import_layer(path : String, package_name : String, import : Noir::ImportGraph::ImportRef) : Layer
      key = "#{Noir::ImportGraph.source_root_for(path, package_name)}\0#{import.path}"
      merged_layer(key) do |visit|
        Noir::ImportGraph.import_files(path, package_name, [import], "kt") { |file| visit.call(file) }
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

    # Pull a file's `{fields, supertypes}` from the shared cache, parsing
    # it once on a miss. Both maps populate together so a DTO file is
    # never parsed twice.
    private def load_file(file : String) : {Index, Hash(String, String)}
      if cached = cached_file(file)
        return cached
      end

      fields = Index.new
      supertypes = Hash(String, String).new
      body = file_body(file)
      Noir::TreeSitter.parse_kotlin(body) do |root|
        fields = TreeSitterKotlinParameterExtractor.extract_class_fields_from(root, body)
        supertypes = TreeSitterKotlinParameterExtractor.extract_class_supertypes_from(root, body)
      end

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
        {@@shared_cache[path] ||= fields, @@shared_super_cache[path] ||= supers}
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

    # Merge inherited fields into each subclass: first pull in files that
    # define still-unresolved superclasses (following supertype edges the
    # controller never imported directly), then fold each chain into one
    # flattened field list.
    private def resolve_inheritance!(result : Index,
                                     supers : Hash(String, String),
                                     origin : Hash(String, String),
                                     package_dir : String)
      return if supers.empty?

      pull_superclass_files!(result, supers, origin, package_dir)

      memo = Hash(String, Array(TreeSitterKotlinParameterExtractor::FieldInfo)).new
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
      iterations = 0

      until pending.empty? || iterations > MAX_INHERITANCE_RESOLUTIONS
        iterations += 1
        cls = pending.shift
        sup = supers[cls]?
        next unless sup
        next if result.has_key?(sup) || supers.has_key?(sup)
        next unless attempted.add?(sup)
        file = origin[cls]?
        next unless file

        pending.concat(load_superclass_files(result, supers, origin, file, package_dir))
      end
    end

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
        Noir::ImportGraph.import_files(subclass_file, package_name, imports, "kt") { |file| absorb_new.call(file) }
      else
        Noir::ImportGraph.related_files(subclass_file, package_name, imports, "kt") { |file| absorb_new.call(file) }
      end

      added
    end

    private def file_package_imports(file : String) : {String, Array(Noir::ImportGraph::ImportRef)}
      package_name = ""
      imports = [] of Noir::ImportGraph::ImportRef
      body = file_body(file)
      Noir::TreeSitter.parse_kotlin(body) do |root|
        package_name = TreeSitterKotlinParameterExtractor.extract_package_name_from(root, body)
        imports = TreeSitterKotlinParameterExtractor.extract_imports_from(root, body)
      end
      {package_name, imports}
    rescue IO::Error
      {"", [] of Noir::ImportGraph::ImportRef}
    end

    # Own fields plus the (already-flattened) superclass fields, deduped
    # by name so an overriding field wins. `visiting` guards supertype
    # cycles; `memo` keeps the walk linear.
    private def effective_fields(cls : String,
                                 result : Index,
                                 supers : Hash(String, String),
                                 memo : Hash(String, Array(TreeSitterKotlinParameterExtractor::FieldInfo)),
                                 visiting : Set(String)) : Array(TreeSitterKotlinParameterExtractor::FieldInfo)
      if cached = memo[cls]?
        return cached
      end

      own = result[cls]? || [] of TreeSitterKotlinParameterExtractor::FieldInfo
      sup = supers[cls]?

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
  end
end
