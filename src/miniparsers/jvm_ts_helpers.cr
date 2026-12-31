require "../ext/tree_sitter/tree_sitter"
require "../utils/c_comments"
require "../utils/kotlin_string_literal"
require "../utils/java_string_literal"

module Noir
  # Private tree-sitter helpers that several JVM extractors used to carry
  # byte-identical copies of. Each group is mixed in (`extend` on the
  # `extend self` extractor modules, `include` on analyzer classes) only by
  # the extractors that had that exact copy.
  #
  # A mixer must not define a same-named, same-arity method of its own:
  # on an `extend self` module the later `extend` sits ahead of the
  # module's own methods, so a local definition would be silently
  # ignored, by the mixer's own calls too.
  module JvmTsHelpers
    # Spring Data paging types. No single request value converts to one, so
    # a command-object field of such a type binds nothing. Wider than the
    # Java extractor's `pageable_type?` on purpose: a `Sort` handler argument
    # binds `sort` through its own resolver, and a `PageRequest` one is not
    # resolved as a `Pageable` at all.
    PAGING_TYPES = Set{"Pageable", "PageRequest", "Sort"}

    # Assignment hops to follow from a raw body read (`getRequestBody()`,
    # `req.body()`) to a parsed JSON object (`reader` -> `body` -> `json`).
    JSON_BODY_TAINT_ROUNDS = 6

    # Extracts first-level JSON keys read from a raw request body in Java
    # handlers (org.json `JSONObject`, org.json.simple `JSONParser`, Gson
    # `JsonParser`, Jackson `ObjectMapper#readTree`, `Map`, etc.).
    #
    # Follows assignments (and `sb.append(var)`) from `body_read_re` to local
    # variables holding the parsed object, then collects `get*("k")`,
    # `opt*("k")`, `path("k")`, `has*("k")`, and `containsKey("k")` calls on
    # those variables (as well as inline parser wrappers). Values pulled out
    # by key are not followed further, so nested keys stay out of the
    # top-level list.
    def self.extract_json_body_keys(text : String, body_read_re : Regex) : Array(String)
      keys = [] of String
      return keys unless text.includes?('"') && text.matches?(body_read_re)
      text = Noir::CComments.strip(text, leak_unterminated_tail: true)
      return keys unless text.includes?('"') && text.matches?(body_read_re)

      tainted = [] of String
      text.scan(/\b([A-Za-z_]\w*)\s*=(?!=)[^;=]*?#{body_read_re.source}/) do |match|
        tainted << match[1] unless tainted.includes?(match[1])
      end

      JSON_BODY_TAINT_ROUNDS.times do
        added = false
        tainted.dup.each do |source|
          escaped = Regex.escape(source)
          # `x = ... source ...;` but not `x = source.get("key")`.
          text.scan(/\b([A-Za-z_]\w*)\s*=(?!=)[^;=]*?\b#{escaped}\b(?!\s*\.\s*(?:(?:get|opt|path|has)\w*|containsKey)\s*\(\s*")/) do |match|
            next if tainted.includes?(match[1])
            tainted << match[1]
            added = true
          end
          # `sb.append(source)`
          text.scan(/\b([A-Za-z_]\w*)\s*\.\s*append\s*\(\s*#{escaped}\b/) do |match|
            next if tainted.includes?(match[1])
            tainted << match[1]
            added = true
          end
        end
        break unless added
      end

      key_access = /\.\s*(?!getBytes\b)(?:(?:get|opt|path|has)\w*|containsKey)\s*\(\s*"([^"]+)"\s*[,)]/
      inline_wrap = /(?:new\s+[\w.]+\s*\(|[\w.]+\s*\.\s*(?:parse\w*|readTree)\s*\()/
      as_json_obj = /(?:\s*\.\s*getAsJsonObject\s*\(\s*\))?/

      tainted.each do |name|
        escaped = Regex.escape(name)
        text.scan(/\b#{escaped}\s*#{key_access.source}/) do |match|
          keys << match[1] unless keys.includes?(match[1])
        end
        text.scan(/#{inline_wrap.source}[^;]{0,300}?\b#{escaped}\b[^;]{0,300}?\)#{as_json_obj.source}\s*#{key_access.source}/) do |match|
          keys << match[1] unless keys.includes?(match[1])
        end
      end

      text.scan(/#{inline_wrap.source}[^;]{0,300}?#{body_read_re.source}[^;]{0,300}?\)#{as_json_obj.source}\s*#{key_access.source}/) do |match|
        keys << match[1] unless keys.includes?(match[1])
      end

      keys
    end

    # Java call/argument plumbing: Helidon SE and the lambda-DSL extractor
    # (Javalin, Spark, Vert.x Web, ...).
    module JavaCalls
      private def argument_list_node(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
        Noir::TreeSitter.each_named_child(call) do |child|
          return child if Noir::TreeSitter.node_type(child) == "argument_list"
        end
        nil
      end

      # `app.get("/x", ...)` and `Spark.get("/x", ...)` both produce
      # a `method_invocation` whose last `identifier` child before the
      # `argument_list` is the method name. Static unqualified calls
      # (`get("/x", ...)` after a static import) only have a single
      # `identifier` child preceding the `argument_list`.
      private def method_invocation_method_name(call : LibTreeSitter::TSNode, source : String) : String
        if name_node = Noir::TreeSitter.field(call, "name")
          return Noir::TreeSitter.node_text(name_node, source)
        end

        result = ""
        Noir::TreeSitter.each_named_child(call) do |child|
          ty = Noir::TreeSitter.node_type(child)
          case ty
          when "identifier"
            result = Noir::TreeSitter.node_text(child, source)
          when "argument_list"
            break
          end
        end
        result
      end

      private def lambda_or_reference_argument?(call : LibTreeSitter::TSNode) : Bool
        args = argument_list_node(call)
        return false unless args
        Noir::TreeSitter.each_named_arg(args) do |arg|
          return true if {"lambda_expression", "method_reference"}.includes?(Noir::TreeSitter.node_type(arg))
        end
        false
      end

      private def first_string_argument(call : LibTreeSitter::TSNode,
                                        source : String,
                                        constants : Hash(String, String)) : String?
        args = argument_list_node(call)
        return unless args
        Noir::TreeSitter.each_named_arg(args) do |arg|
          case Noir::TreeSitter.node_type(arg)
          when "string_literal", "identifier", "field_access", "scoped_identifier", "binary_expression", "parenthesized_expression"
            if value = resolve_string_value(arg, source, constants)
              return value
            end
          end
        end
        nil
      end

      private def resolve_string_value(node : LibTreeSitter::TSNode,
                                       source : String,
                                       constants : Hash(String, String)) : String?
        JavaStringLiteral.resolve(node, source) { |name| resolve_constant_reference(name, constants) }
      end

      private def resolve_constant_reference(name : String, constants : Hash(String, String)) : String?
        if resolved = constants[name]?
          return resolved
        end

        suffix = ".#{name}"
        matches = constants.compact_map do |key, value|
          key.ends_with?(suffix) ? value : nil
        end.uniq!
        matches.size == 1 ? matches.first : nil
      end

      private def first_class_literal_type(call : LibTreeSitter::TSNode, source : String) : String?
        args = argument_list_node(call)
        return unless args
        Noir::TreeSitter.each_named_arg(args) do |arg|
          next unless Noir::TreeSitter.node_type(arg) == "class_literal"
          Noir::TreeSitter.each_named_child(arg) do |child|
            case Noir::TreeSitter.node_type(child)
            when "type_identifier", "scoped_type_identifier"
              return Noir::TreeSitter.node_text(child, source)
            end
          end
        end
        nil
      end

      # Pull the lambda's body (`block` or expression) out of the
      # call's argument list. Returns nil if no lambda is passed.
      private def lambda_body_in_args(call : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
        args = argument_list_node(call)
        return unless args
        Noir::TreeSitter.each_named_arg(args) do |arg|
          next unless Noir::TreeSitter.node_type(arg) == "lambda_expression"
          Noir::TreeSitter.each_named_arg(arg) do |child|
            ty = Noir::TreeSitter.node_type(child)
            # The lambda parameter list (identifier / formal_parameters /
            # inferred_parameters) precedes the body — skip it.
            next if ty == "identifier" || ty == "formal_parameters" || ty == "inferred_parameters"
            return child
          end
        end
        nil
      end

      private def method_body_index(root : LibTreeSitter::TSNode, source : String) : Hash(String, LibTreeSitter::TSNode)
        bodies = Hash(String, LibTreeSitter::TSNode).new

        walk_method_declarations(root) do |method|
          name_node = Noir::TreeSitter.field(method, "name")
          body = Noir::TreeSitter.field(method, "body")
          next unless name_node && body

          name = Noir::TreeSitter.node_text(name_node, source)
          bodies[name] ||= body
        end

        bodies
      end

      private def walk_method_declarations(node : LibTreeSitter::TSNode, depth : Int32 = 0, &block : LibTreeSitter::TSNode ->)
        # Real code never nests method declarations anywhere near
        # MAX_AST_DEPTH, so this is output-preserving; it only stops runaway
        # recursion on pathologically deep input (see extractor_recursion_depth_spec).
        return if depth > Noir::TreeSitter::MAX_AST_DEPTH

        if Noir::TreeSitter.node_type(node) == "method_declaration"
          block.call(node)
        end

        Noir::TreeSitter.each_named_child(node) do |child|
          walk_method_declarations(child, depth + 1, &block)
        end
      end
    end

    # Java `implements` / supertype names: Spring, JAX-RS and Micronaut.
    module JavaSupertypes
      # Simple names of the `implements` interfaces, read straight from the
      # tree-sitter `interfaces` field (a `super_interfaces` node wrapping a
      # `type_list`).
      #
      # Reading the field rather than slicing the class node's text at the
      # first `{` matters: the node text starts at the `modifiers` child, so
      # a class-level annotation whose arguments contain a brace —
      # `@Produces({MediaType.APPLICATION_JSON})`, `@RequestMapping({"/api"})`,
      # `@CrossOrigin(origins = {...})` — was mistaken for the class body and
      # cut the header off before `implements` was ever reached, silently
      # killing interface route inheritance.
      private def implemented_interface_names(class_decl : LibTreeSitter::TSNode, source : String) : Array(String)
        names = [] of String
        return names unless interfaces = Noir::TreeSitter.field(class_decl, "interfaces")

        Noir::TreeSitter.each_named_child(interfaces) do |child|
          if Noir::TreeSitter.node_type(child) == "type_list"
            Noir::TreeSitter.each_named_child(child) do |type_node|
              append_simple_type_name(type_node, source, names)
            end
          else
            append_simple_type_name(child, source, names)
          end
        end
        names
      end

      # Appends the simple name of a type node — generics dropped, package
      # qualifier dropped, any leading `@Annotation` on an `annotated_type`
      # discarded — skipping empties and duplicates.
      private def append_simple_type_name(type_node : LibTreeSitter::TSNode, source : String, names : Array(String))
        name = strip_generic_arguments(Noir::TreeSitter.node_text(type_node, source))
        name = name.split(/\s+/).last? || name
        return if name.empty?
        if idx = name.rindex('.')
          name = name[(idx + 1)..]
        end
        names << name unless name.empty? || names.includes?(name)
      end

      private def strip_generic_arguments(text : String) : String
        String.build do |io|
          depth = 0
          text.each_char do |char|
            case char
            when '<'
              depth += 1
            when '>'
              depth -= 1 if depth > 0
            else
              io << char if depth == 0
            end
          end
        end.strip
      end
    end

    JAVA_TYPE_DECLARATIONS = Set{"class_declaration", "interface_declaration", "enum_declaration", "record_declaration", "annotation_type_declaration"}

    # Source name within the package, including enclosing types. Nested
    # DTOs and MVC contracts share this spelling (Outer.Inner).
    def self.java_type_name(decl : LibTreeSitter::TSNode, name : String, source : String) : String
      qualified = name
      node = decl
      while node = Noir::TreeSitter.parent(node)
        next unless JAVA_TYPE_DECLARATIONS.includes?(Noir::TreeSitter.node_type(node))
        next unless outer = Noir::TreeSitter.field(node, "name")
        qualified = "#{Noir::TreeSitter.node_text(outer, source)}.#{qualified}"
      end
      qualified
    end

    # Java declaration and annotation node readers: JAX-RS and Micronaut.
    module JavaDecls
      private def walk_classes(node : LibTreeSitter::TSNode, &block : LibTreeSitter::TSNode ->)
        ty = Noir::TreeSitter.node_type(node)
        block.call(node) if ty == "class_declaration" || ty == "interface_declaration"
        Noir::TreeSitter.each_named_child(node) do |child|
          walk_classes(child, &block)
        end
      end

      private def type_identifier_text(decl : LibTreeSitter::TSNode, source : String) : String
        Noir::TreeSitter.each_named_child(decl) do |child|
          if Noir::TreeSitter.node_type(child) == "identifier"
            return Noir::TreeSitter.node_text(child, source)
          end
        end
        ""
      end

      private def method_name_of(method : LibTreeSitter::TSNode, source : String) : String?
        Noir::TreeSitter.each_named_child(method) do |child|
          return Noir::TreeSitter.node_text(child, source) if Noir::TreeSitter.node_type(child) == "identifier"
        end
        nil
      end

      private def formal_parameters_node(method : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
        Noir::TreeSitter.each_named_child(method) do |child|
          return child if Noir::TreeSitter.node_type(child) == "formal_parameters"
        end
        nil
      end

      private def annotation_simple_name(ann : LibTreeSitter::TSNode, source : String) : String
        Noir::TreeSitter.each_named_child(ann) do |child|
          case Noir::TreeSitter.node_type(child)
          when "identifier", "scoped_identifier"
            full = Noir::TreeSitter.node_text(child, source)
            return last_segment(full)
          end
        end
        ""
      end

      private def last_segment(text : String) : String
        if idx = text.rindex('.')
          text[(idx + 1)..]
        else
          text
        end
      end

      private def annotation_args_node(ann : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
        Noir::TreeSitter.each_named_child(ann) do |child|
          return child if Noir::TreeSitter.node_type(child) == "annotation_argument_list"
        end
        nil
      end
    end

    # The `modifiers` child and an annotation's simple name, Java and Kotlin.
    module Modifiers
      private def find_modifiers(decl : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
        count = LibTreeSitter.ts_node_named_child_count(decl)
        count.times do |i|
          child = LibTreeSitter.ts_node_named_child(decl, i.to_u32)
          return child if Noir::TreeSitter.node_type(child) == "modifiers"
        end
        nil
      end

      private def simple_annotation_name(full : String) : String
        if idx = full.rindex('.')
          full[(idx + 1)..]
        else
          full
        end
      end
    end

    # Kotlin class-declaration readers: the Kotlin route and parameter
    # extractors. Needs `Modifiers` alongside.
    module KotlinDecls
      private def abstract_type?(decl : LibTreeSitter::TSNode, source : String) : Bool
        if mods = find_modifiers(decl)
          Noir::TreeSitter.each_named_child(mods) do |child|
            return true if Noir::TreeSitter.node_text(child, source) == "abstract"
          end
        end
        false
      end

      # Kotlin's `class_declaration` names its class via a child
      # `type_identifier`. Nested `object_declaration` / `interface_declaration`
      # follow the same shape.
      private def type_identifier_text(decl : LibTreeSitter::TSNode, source : String) : String
        if Noir::TreeSitter.node_type?(decl, "call_expression")
          if name = Noir::TreeSitter.first_named_arg(decl)
            return Noir::TreeSitter.node_text(name, source) if Noir::TreeSitter.node_type?(name, "simple_identifier")
          end
        end
        if Noir::TreeSitter.node_type?(decl, "infix_expression") && class_infix?(decl, source)
          return Noir::TreeSitter.node_text(LibTreeSitter.ts_node_named_child(decl, 1_u32), source)
        end
        count = LibTreeSitter.ts_node_named_child_count(decl)
        count.times do |i|
          child = LibTreeSitter.ts_node_named_child(decl, i.to_u32)
          if Noir::TreeSitter.node_type(child) == "type_identifier"
            return Noir::TreeSitter.node_text(child, source)
          end
        end
        ""
      end

      # The `infix_expression` at the end of a `prefix_expression` chain
      # when it reads as `class Name { ... }`: tree-sitter-kotlin can parse
      # `@A class Name { ... }` after another class that way, with no ERROR node.
      private def infix_class_expression(node : LibTreeSitter::TSNode, source : String, depth : Int32 = 0) : LibTreeSitter::TSNode?
        return if depth > Noir::TreeSitter::MAX_AST_DEPTH
        count = LibTreeSitter.ts_node_named_child_count(node)
        count.times do |i|
          child = LibTreeSitter.ts_node_named_child(node, i.to_u32)
          case Noir::TreeSitter.node_type(child)
          when "prefix_expression"
            return infix_class_expression(child, source, depth + 1)
          when "infix_expression"
            return child if class_infix?(child, source)
          end
        end
        nil
      end

      private def class_infix?(node : LibTreeSitter::TSNode, source : String) : Bool
        return false unless LibTreeSitter.ts_node_named_child_count(node) == 3
        keyword = LibTreeSitter.ts_node_named_child(node, 0_u32)
        name = LibTreeSitter.ts_node_named_child(node, 1_u32)
        body = LibTreeSitter.ts_node_named_child(node, 2_u32)
        Noir::TreeSitter.node_type(keyword) == "simple_identifier" &&
          Noir::TreeSitter.node_text(keyword, source) == "class" &&
          Noir::TreeSitter.node_type(name) == "simple_identifier" &&
          Noir::TreeSitter.node_type(body) == "lambda_literal"
      end

      # `@A("/x") class Api { ... }` may become an annotation followed by
      # the infix expression `("/x") class Api { ... }`. Keep the class call
      # only when the middle token is the class keyword and it has a body.
      private def split_annotated_class(node, source, depth = 0) : LibTreeSitter::TSNode?
        return if depth > Noir::TreeSitter::MAX_AST_DEPTH
        Noir::TreeSitter.each_named_arg(node) do |child|
          if Noir::TreeSitter.node_type?(child, "prefix_expression")
            return split_annotated_class(child, source, depth + 1)
          end
          next unless Noir::TreeSitter.node_type?(child, "infix_expression") && Noir::TreeSitter.named_arg_count(child) == 3
          keyword = LibTreeSitter.ts_node_named_child(child, 1_u32)
          target = LibTreeSitter.ts_node_named_child(child, 2_u32)
          next unless Noir::TreeSitter.node_type?(keyword, "simple_identifier") && Noir::TreeSitter.node_text(keyword, source) == "class"
          next unless Noir::TreeSitter.node_type?(target, "call_expression")
          first = Noir::TreeSitter.first_named_arg(target)
          next unless first && Noir::TreeSitter.node_type?(first, "simple_identifier")
          return target
        end
        nil
      end

      private def leaf_type_name(node : LibTreeSitter::TSNode, source : String) : String
        case Noir::TreeSitter.node_type(node)
        when "type_identifier"
          Noir::TreeSitter.node_text(node, source)
        else
          result = ""
          Noir::TreeSitter.each_named_child(node) do |child|
            name = leaf_type_name(child, source)
            unless name.empty?
              result = name
              break
            end
          end
          result
        end
      end
    end

    KOTLIN_EXPRESSION_DEPTH =   64
    KOTLIN_EXPRESSION_SIZE  = 4096

    # Use identifier nodes when trivia changes a qualified constant's
    # spelling. Whitespace inside a backtick identifier is part of its name.
    def self.kotlin_constant_reference(node : LibTreeSitter::TSNode, source : String) : String?
      text = Noir::TreeSitter.node_text(node, source)
      return if text.bytesize > KOTLIN_EXPRESSION_SIZE
      return text unless text.matches?(/[\s\/`?]/)
      String.build do |io|
        return unless append_kotlin_reference(node, source, io, 0)
      end
    end

    private def self.append_kotlin_reference(node, source, io, depth) : Bool
      return false if depth > KOTLIN_EXPRESSION_DEPTH
      case Noir::TreeSitter.kotlin_node_type(node)
      when "simple_identifier", "type_identifier"
        io << Noir::TreeSitter.node_text(node, source).strip('`')
        true
      when "navigation_expression"
        owner = Noir::TreeSitter.first_named_arg(node)
        return false unless owner && append_kotlin_reference(owner, source, io, depth + 1)
        Noir::TreeSitter.each_named_arg(node) do |suffix|
          next if suffix.id == owner.id
          return false unless Noir::TreeSitter.node_type?(suffix, "navigation_suffix")
          return false if Noir::TreeSitter.node_text(suffix, source).lstrip.starts_with?("?.")
          name = Noir::TreeSitter.first_named_arg(suffix)
          return false unless name && Noir::TreeSitter.node_type?(name, "simple_identifier")
          io << '.'
          return false unless append_kotlin_reference(name, source, io, depth + 1)
        end
        true
      else
        false
      end
    end

    def self.kotlin_array_constructor?(node : LibTreeSitter::TSNode, source : String) : Bool
      first = Noir::TreeSitter.first_named_child(node)
      return false unless first
      case Noir::TreeSitter.node_type(first)
      when "simple_identifier"
        Noir::TreeSitter.node_text(first, source) == "arrayOf"
      when "navigation_expression"
        receiver = Noir::TreeSitter.first_named_child(first)
        return false unless receiver && Noir::TreeSitter.node_type(receiver) == "simple_identifier"
        return false unless Noir::TreeSitter.node_text(receiver, source) == "kotlin"
        suffixes = 0
        name = ""
        Noir::TreeSitter.each_named_child(first) do |child|
          next unless Noir::TreeSitter.node_type(child) == "navigation_suffix"
          suffixes += 1
          Noir::TreeSitter.each_named_child(child) do |part|
            name = Noir::TreeSitter.node_text(part, source) if Noir::TreeSitter.node_type(part) == "simple_identifier"
          end
        end
        suffixes == 1 && name == "arrayOf"
      else
        false
      end
    end

    def self.kotlin_string_addition?(node : LibTreeSitter::TSNode) : Bool
      LibTreeSitter.ts_node_child_count(node).times do |i|
        child = LibTreeSitter.ts_node_child(node, i.to_u32)
        return false if Noir::TreeSitter.node_type(child) == "-"
      end
      true
    end

    # Ktor and http4k expressions share constant/concatenation resolution,
    # but each keeps its own decode_string_literal for template placeholders;
    # it gets both tables so `"$CONST/x"` resolves like `CONST + "/x"`.
    module KotlinStringValues
      private def resolve_string_value(node : LibTreeSitter::TSNode,
                                       source : String,
                                       string_constants : Hash(String, String),
                                       local_string_constants : Hash(String, String),
                                       depth : Int32 = 0) : String?
        return if depth > JvmTsHelpers::KOTLIN_EXPRESSION_DEPTH
        case Noir::TreeSitter.node_type(node)
        when "string_literal"
          decode_string_literal(node, source, string_constants, local_string_constants)
        when "simple_identifier"
          KotlinStringLiteral.render(local_string_constants[Noir::TreeSitter.node_text(node, source)]?)
        when "navigation_expression"
          text = JvmTsHelpers.kotlin_constant_reference(node, source) || return
          KotlinStringLiteral.render(local_string_constants[text]? || string_constants[text]?)
        when "parenthesized_expression"
          Noir::TreeSitter.each_named_arg(node) do |child|
            return resolve_string_value(child, source, string_constants, local_string_constants, depth + 1)
          end
        when "additive_expression"
          return unless JvmTsHelpers.kotlin_string_addition?(node)
          size = 0
          parts = [] of String
          Noir::TreeSitter.each_named_arg(node) do |child|
            part = resolve_string_value(child, source, string_constants, local_string_constants, depth + 1)
            return unless part
            size += part.bytesize
            return if size > JvmTsHelpers::KOTLIN_EXPRESSION_SIZE
            parts << part
          end
          parts.join
        end
      end
    end

    # Kotlin `navigation_expression` tail: http4k, Ktor and the Kotlin
    # route extractor.
    module KotlinNavigation
      private def last_navigation_segment(node : LibTreeSitter::TSNode, source : String) : String
        result = nil
        Noir::TreeSitter.each_named_child(node) do |child|
          case Noir::TreeSitter.kotlin_node_type(child)
          when "simple_identifier"
            result = child
          when "navigation_suffix"
            Noir::TreeSitter.each_named_child(child) do |sub|
              if Noir::TreeSitter.kotlin_node_type(sub) == "simple_identifier"
                result = sub
              end
            end
          end
        end
        result ? Noir::TreeSitter.node_text(result, source) : ""
      end
    end
  end
end
