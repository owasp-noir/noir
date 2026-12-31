require "../../utils/url_path"
require "../../ext/tree_sitter/tree_sitter"
require "../kotlin_source_mask"
require "../jvm_ts_helpers"
require "../extraction_result_cache"
require "../../utils/kotlin_string_literal"

module Noir
  # Tree-sitter-backed Kotlin route extractor.
  #
  # Spring-style annotation routing — class-level `@RequestMapping`-family
  # annotations composing with method-level mapping annotations. Mirrors
  # `TreeSitterJavaRouteExtractor` but for Kotlin's distinct AST shape
  # (annotations live in `modifiers`, functions use
  # `function_declaration`, primary constructors carry DTO fields, etc.).
  #
  # This file holds the class-tree walking, mapping prefixes and
  # controller/interface/Feign routes; the sibling files in this
  # directory reopen the module with one concern each (STOMP, GraphQL,
  # gateway, WebFlux functional DSL, shared decoding helpers).
  #
  # Ktor's DSL `routing { get("/x") { ... } }` is a different authoring
  # style and lives in a separate walker
  # (kotlin_ktor_route_extractor_ts.cr).
  module TreeSitterKotlinRouteExtractor
    extend self
    extend JvmTsHelpers::Modifiers
    extend JvmTsHelpers::KotlinDecls
    extend JvmTsHelpers::KotlinNavigation

    # Spring mapping annotation names → HTTP verb. `nil` means look at
    # the annotation's `method =` argument. Same table as the Java
    # extractor for consistency.
    ANNOTATION_VERBS = {
      "GetMapping"     => "GET",
      "PostMapping"    => "POST",
      "PutMapping"     => "PUT",
      "DeleteMapping"  => "DELETE",
      "PatchMapping"   => "PATCH",
      "RequestMapping" => nil,
    }

    # Several JVM analyzers collect these same per-file constants. Keep the
    # source-only result across them; callers receive a copy before adding
    # imports or cross-file values of their own.
    @@string_constants_memo = Hash(UInt64, Hash(String, String)).new
    @@string_constants_mutex = Mutex.new
    ExtractionResultCache.register_clearer do
      @@string_constants_mutex.synchronize { @@string_constants_memo.clear }
    end

    private record MappingPrefixes, paths : Array(String), unresolved : Bool = false, unread_paths : Set(String)? = nil do
      def unread?(path : String) : Bool
        unresolved || !!unread_paths.try(&.includes?(path))
      end
    end

    struct Route
      getter verb : String        # upper-cased HTTP verb
      getter path : String        # full path (class prefix + method path)
      getter class_name : String  # enclosing class simple name, or ""
      getter method_name : String # Kotlin function name, or "" when class-level only
      getter line : Int32         # 0-based line of the method annotation
      getter handler_reference : String?
      getter inline_callees : Array(NamedTuple(name: String, line: Int32))
      getter messaging_destinations : Array(String)
      getter? prefix_unresolved : Bool
      getter signature_line : Int32? # 0-based line of the function name (the handler), nil for class-level routes

      getter declaration_byte : UInt32?
      # A byte span is valid after extract_routes releases its syntax tree.
      getter inline_span : Tuple(UInt32, UInt32)?

      def initialize(@verb, @path, @class_name, @method_name, @line, @handler_reference = nil,
                     @inline_callees = [] of NamedTuple(name: String, line: Int32),
                     @messaging_destinations = [] of String, @signature_line = nil, @prefix_unresolved = false, @declaration_byte = nil, @inline_span = nil)
      end
    end

    # A constructor parameter of a composed annotation and the mapping
    # attribute its `@get:AliasFor` binds it to: `:path`, `:method`, `:none`
    # (sets no route attribute) or `:unknown` (cannot tell, so a use that
    # passes it leaves its routes flagged unresolved).
    record MetaParam, name : String, target : Symbol, empty_default : Bool, vararg : Bool = false

    # What a composed annotation (`annotation class X` carrying a mapping
    # annotation) maps: the verb its mapping fixes, else its `method =` list,
    # plus its constructor parameters in declaration order.
    record MetaMapping, verb : String?, paths : Array(String), methods : Array(String),
      params : Array(MetaParam) = [] of MetaParam
    alias MetaMappings = Hash(String, MetaMapping)

    struct ControllerInterfaceImplementation
      getter class_name : String
      getter interface_names : Array(String)
      getter path : String
      getter line : Int32

      getter? prefix_unresolved : Bool

      def initialize(@class_name, @interface_names, @path, @line, @prefix_unresolved = false)
      end
    end

    def extract_routes(source : String, string_constants = Hash(String, String).new) : Array(Route)
      routes = [] of Route
      Noir::TreeSitter.parse_kotlin(source) do |root|
        routes = extract_routes_from(root, source, string_constants)
      end
      routes
    end

    # `class`/`object`/`interface` after any modifiers (`internal object`,
    # `data object`, `enum class`). A `companion object` is not a type of
    # its own: its constants are read through the enclosing class.
    KOTLIN_TYPE_DECL_RE = /^\s*(?:(?:public|private|protected|internal|data|enum|sealed|abstract|open|inner|annotation|value|inline|fun|expect|actual|final)\s+)*(?:class|object|interface)\s+([A-Za-z_][A-Za-z0-9_]*)/

    def extract_string_constants(source : String) : Hash(String, String)
      # Both supported declaration forms need `val` and an assignment.
      # Skip hashing and masking files without assignments or declarations.
      return Hash(String, String).new unless source.includes?('=') && source.includes?("val")
      # A constant may concatenate only references, without any quotes.
      return Hash(String, String).new unless source.includes?('"') || source.includes?('+')

      # Ordinary vals must start with a literal. Handler locals like
      # val page = req.query("page") have quotes only inside calls. Keep
      # comments and line breaks after '=' eligible, and let const
      # concatenations start with a reference.
      return Hash(String, String).new unless source.includes?("const") || source.matches?(/=\s*["\/]/)

      key = ExtractionResultCache.key(source, "kotlin_string_constants")
      cached = ExtractionResultCache.fetch(@@string_constants_memo, key, mutex: @@string_constants_mutex) do
        extract_string_constants_uncached(source)
      end
      cached.dup
    end

    private def extract_string_constants_uncached(source : String) : Hash(String, String)
      constants = Hash(String, String).new
      package_name = ""
      # Enclosing `class`/`object`/`interface` names with the brace depth
      # each was declared at, so a constant after a nested `object` keeps
      # its outer prefix and a nested one also registers `Outer.Inner.NAME`.
      type_stack = [] of Tuple(String, Int32)
      # A type whose header has not reached its `{` yet: name, open parens.
      pending : Tuple(String, Int32)? = nil
      depth = 0
      # Read declarations and structure from the string/comment-blanked view.
      # Literal examples must not declare constants, packages or enclosing types.
      scrubbed_lines = Noir::KotlinSourceMask.visible(source, include_template_code: true).lines
      # Keep literal values separately and slice them only after locating a
      # visible declaration. Both views line up by character, not UTF-8 byte.
      code_lines = Noir::KotlinSourceMask.code_only(source).lines

      code_lines.each_with_index do |line, idx|
        structural = scrubbed_lines[idx]? || line
        next if structural.blank?

        if package_name.empty?
          if match = structural.match(/^\s*package\s+([A-Za-z_][A-Za-z0-9_.]*)/)
            package_name = match[1]
          end
        end

        # One line can hold several declarations (`object P { const val
        # A = "/a"; const val B = "/b" }`), so scan it statement by statement.
        each_statement(line, structural) do |statement, value_range, delimiter|
          # A type is a parent only once its own `{` opens: a body-less
          # `data class Dto(val id: Long)` encloses nothing after it. The
          # header may run over several lines (constructor parameters,
          # `: Super`, `where`), so it stays pending until its `{` or the
          # next declaration.
          in_header = false
          if match = statement.match(KOTLIN_TYPE_DECL_RE)
            pending = {match[1], statement.count('(') - statement.count(')')}
            in_header = true
          elsif current = pending
            parens = current[1] + statement.count('(') - statement.count(')')
            rest = statement.lstrip
            if current[1] > 0 || rest.empty? || rest.starts_with?(':') || rest.starts_with?("where")
              pending = {current[0], parens}
              in_header = true
            else
              pending = nil
            end
          end
          if (current = pending) && delimiter == '{' && current[1] <= 0
            # A body-less sibling type declared at this depth is not a parent.
            while (top = type_stack.last?) && top[1] >= depth
              type_stack.pop
            end
            type_stack << {current[0], depth}
            pending = nil
          end

          name = value = nil
          if declaration = statement.match(STRING_DECL_RE)
            expression = line.byte_slice(value_range)[declaration.end(0)..].lstrip
            name = declaration[2]
            expression = continued_initializer(expression, idx, code_lines, scrubbed_lines) unless delimiter
            if expression
              value = concat_as_template(expression) if declaration[1]?
              value ||= KotlinStringLiteral.value(expression, template: true)
            end
          end

          if name && value
            constants[name] ||= value
            if type_stack.empty?
              # A top-level const is imported as `pkg.NAME`; a `val` inside a
              # top-level function body or a constructor header is not.
              constants["#{package_name}.#{name}"] ||= value if depth == 0 && !in_header && !package_name.empty?
            else
              qualified = type_stack.join('.', &.[0])
              constants["#{type_stack.last[0]}.#{name}"] ||= value
              constants["#{qualified}.#{name}"] ||= value
              constants["#{package_name}.#{qualified}.#{name}"] ||= value unless package_name.empty?
            end
          end

          case delimiter
          when '{'
            depth += 1
          when '}'
            depth -= 1
            while (top = type_stack.last?) && depth <= top[1]
              type_stack.pop
            end
          end
        end
      end

      # Same-file references resolve here; cross-file ones stay as `$REF`
      # for the analyzer's second pass over every file's constants.
      expand_constant_interpolations(constants)
    end

    # Follow only an unfinished initializer. The outer statement scan still
    # owns type scopes and any declarations after the terminating delimiter.
    # Use the character-aligned structural view for delimiters: semicolons
    # and braces inside a raw string are part of its value.
    private def continued_initializer(first : String, index : Int32, lines : Array(String), masks : Array(String)) : String?
      part = first
      raw = false
      buffer : String::Builder? = nil
      start = index
      loop do
        offset = 0
        while quote = part.byte_index(%("""), offset)
          raw = !raw
          offset = quote + 3
        end
        break unless raw || part.blank? || part.rstrip.ends_with?('+')
        buffer ||= String::Builder.new
        return if buffer.bytesize + part.bytesize >= 16_384
        buffer << part << '\n'
        index += 1
        return if index >= lines.size || index - start > 64
        line = lines[index]
        each_statement(line, masks[index]) do |_, range, delimiter|
          return if buffer.bytesize + range.end > 16_384
          part = line.byte_slice(range)
          return (buffer << part).to_s if delimiter
          break
        end
      end

      # A dot can legally start a new Kotlin line. A transformed literal
      # such as "/X"\n.lowercase() is not a complete path.
      index += 1
      while following = lines[index]?
        unless following.blank?
          tail = following.lstrip
          return if tail.starts_with?('.') || tail.starts_with?("?.")
          break
        end
        index += 1
      end
      buffer ? (buffer << part).to_s : first
    end

    # Yield each structural statement, its byte range in the char-aligned
    # value view, and its ending delimiter (nil for the tail). Only a real
    # constant needs to copy its value view; other statements use the mask.
    private def each_statement(line : String, structural : String, &)
      reader = Char::Reader.new(line)
      start = 0
      structural_start = structural_offset = 0
      structural.each_char do |char|
        break unless reader.has_next?
        pos = reader.pos
        reader.next_char
        structural_end = structural_offset
        structural_offset += char.bytesize
        next unless char.in?('{', '}', ';')
        yield structural.byte_slice(structural_start, structural_end - structural_start), start...pos, char
        start = reader.pos
        structural_start = structural_offset
      end
      yield structural.byte_slice(structural_start), start...line.bytesize, nil
    end

    # `const val X = A + "/b" + Paths.C`: string literals and (dotted)
    # constant names joined by `+`. Only `const` — annotation arguments
    # must be compile-time constants, so a plain `val` concatenation can
    # never reach a mapping path. The literal-only regex below would
    # otherwise keep just the first literal of such a line.
    # Stop at `=`: whitespace after it in the mask also covers the literal.
    STRING_DECL_RE = /\b(?:(const)\s+)?val\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?::\s*String)?\s*=/

    # `A + "/b"` means exactly `"${A}/b"` in Kotlin, so return it in
    # template form for the interpolation pass to resolve. Nil unless
    # `expression` is two or more such terms and nothing else. A byte
    # walk, not a regex: one repeated-group regex runs out of PCRE2 JIT
    # stack on a line of thousands of terms, and per-term anchored
    # matches re-validate the whole line each time (quadratic).
    private def concat_as_template(expression : String) : String?
      return unless expression.includes?('+')
      bytes = expression.to_slice
      i = 0
      terms = 0
      template = String.build do |io|
        loop do
          i = skip_ascii_space(bytes, i)
          return if i >= bytes.size
          start = i
          if bytes[i] === '"'
            literal = KotlinStringLiteral.read(expression, i, template: true)
            return unless literal
            # A short reference ends at the closing quote, even if the
            # next literal begins with another identifier character.
            text, i = literal
            if text.includes?('$')
              text = text.sub(/\$([A-Za-z_][A-Za-z0-9_]*)\z/) { |_, match| "${#{match[1]}}" }
            end
            io << text
          elsif bytes[i].unsafe_chr.ascii_letter? || bytes[i] === '_'
            while i < bytes.size && (bytes[i].unsafe_chr.ascii_alphanumeric? || bytes[i] === '_' || bytes[i] === '.')
              i += 1
            end
            io << "${"
            io.write(bytes[start...i])
            io << '}'
          else
            return
          end
          terms += 1
          i = skip_ascii_space(bytes, i)
          i = skip_ascii_space(bytes, i + 1) if i < bytes.size && bytes[i] === ';'
          break if i >= bytes.size
          return unless bytes[i] === '+'
          i += 1
        end
      end
      terms > 1 ? template : nil
    end

    private def skip_ascii_space(bytes : Bytes, i : Int32) : Int32
      while i < bytes.size && bytes[i].unsafe_chr.ascii_whitespace?
        i += 1
      end
      i
    end

    # A resolved route constant is a URL path; anything longer is a
    # template chain doubling itself (`B = "$A$A"`, `C = "$B$B"`, ...),
    # which used to grow until the analyzer failed. Such a value is left
    # unexpanded.
    MAX_EXPANDED_CONSTANT_SIZE = 4096

    # Resolve Kotlin string-template interpolations inside collected
    # constant values, e.g. `const val STATIC_URL = "$PUBLIC_URL/static"`
    # with `PUBLIC_URL = "/public"` becomes `/public/static`. The regex
    # capture in `extract_string_constants` stores the raw `$PUBLIC_URL`
    # text, so without this a path built from such a constant keeps the
    # literal `$VAR` (or, as an inline annotation literal, mis-parses it
    # as a `{VAR}` path placeholder). Unresolved references (e.g. Spring
    # `${config.property}` placeholders) are left untouched. Bounded
    # iterations resolve transitive chains. Names missing from
    # `constants` are looked up in `fallback` (another file's constants).
    def expand_constant_interpolations(constants : Hash(String, String),
                                       fallback : Hash(String, String)? = nil) : Hash(String, String)
      return constants unless constants.any? { |_, v| v.includes?('$') }
      result = constants.dup
      3.times do
        changed = false
        result.each do |name, value|
          next unless value.includes?('$')
          expanded = expand_interpolation(value, result, fallback)
          if expanded != value
            result[name] = expanded
            changed = true
          end
        end
        break unless changed
      end
      result
    end

    TEMPLATE_REF_RE = /\$\{([A-Za-z_][A-Za-z0-9_.]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)/

    private def expand_interpolation(value : String, constants : Hash(String, String),
                                     fallback : Hash(String, String)? = nil) : String
      # Size the result before building it: a value of many refs to
      # near-cap values would otherwise allocate megabytes per pass only
      # to be thrown away.
      size = value.bytesize
      value.scan(TEMPLATE_REF_RE) do |match|
        ident = match[1]? || match[2]
        if resolved = constants[ident]? || fallback.try(&.[ident]?)
          size += resolved.bytesize - match[0].bytesize
          return value if size > MAX_EXPANDED_CONSTANT_SIZE
        end
      end

      value.gsub(TEMPLATE_REF_RE) do
        ident = $~[1]? || $~[2]
        constants[ident]? || fallback.try(&.[ident]?) || $~[0]
      end
    end

    # `_from(root, source)` — accept a pre-parsed root so the Kotlin
    # Spring analyzer can amortise the parse across multiple
    # extractions on the same file. Tree lifetime is the caller's
    # responsibility.
    def extract_routes_from(root : LibTreeSitter::TSNode,
                            source : String,
                            string_constants = Hash(String, String).new,
                            local_string_constants : Hash(String, String)? = nil,
                            inert_annotations : Set(String)? = nil,
                            meta_mappings : MetaMappings? = nil,
                            referenced_elsewhere : Proc(String, Bool)? = nil,
                            include_inline_callees : Bool = true) : Array(Route)
      routes = [] of Route
      file_constants = local_string_constants || extract_string_constants(source)
      walk_classes(root, source, MappingPrefixes.new([""]), routes, string_constants, file_constants, inert_annotations: inert_annotations, meta_mappings: meta_mappings)
      collect_gateway_routes(source, string_constants, routes)
      collect_webflux_functional_routes(root, source, string_constants, file_constants, routes, include_inline_callees)
      collect_route_builder_routes(root, source, string_constants, file_constants, routes, referenced_elsewhere)
      routes
    end

    def extract_interface_routes_from(root : LibTreeSitter::TSNode,
                                      source : String,
                                      string_constants = Hash(String, String).new,
                                      local_string_constants : Hash(String, String)? = nil,
                                      meta_mappings : MetaMappings? = nil) : Hash(String, Array(Route))
      routes = Hash(String, Array(Route)).new { |hash, key| hash[key] = [] of Route }
      file_constants = local_string_constants || extract_string_constants(source)
      walk_interface_routes(root, source, routes, string_constants, file_constants, meta_mappings: meta_mappings)
      routes
    end

    # Add the composed mapping annotations declared under `node` to `sink`.
    def extract_meta_mappings_from(root : LibTreeSitter::TSNode,
                                   source : String,
                                   sink : MetaMappings,
                                   string_constants = Hash(String, String).new,
                                   local_string_constants = Hash(String, String).new,
                                   depth : Int32 = 0) : Nil
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      if Noir::TreeSitter.kotlin_node_type(root) == "class_declaration" && annotation_class?(root, source)
        each_annotation(root, source) do |name, args|
          next unless ANNOTATION_VERBS.has_key?(name)
          key = type_identifier_text(root, source)
          mapping = MetaMapping.new(
            ANNOTATION_VERBS[name], annotation_paths(args, source, string_constants, local_string_constants),
            annotation_methods(args, source), meta_params(root, source, name)
          )
          # The index is keyed by simple name: when two declarations in one
          # source share it, a use cannot tell which one applies.
          if (seen = sink[key]?) && seen != mapping
            mapping = mapping.copy_with(params: [] of MetaParam)
          end
          sink[key] = mapping
          break
        end
        return
      end
      Noir::TreeSitter.each_named_child(root) do |child|
        extract_meta_mappings_from(child, source, sink, string_constants, local_string_constants, depth + 1)
      end
    end

    private def annotation_class?(decl : LibTreeSitter::TSNode, source : String) : Bool
      if mods = find_modifiers(decl)
        Noir::TreeSitter.each_named_child(mods) do |child|
          return true if Noir::TreeSitter.node_text(child, source) == "annotation"
        end
      end
      false
    end

    def extract_controller_interface_implementations_from(root : LibTreeSitter::TSNode,
                                                          source : String,
                                                          string_constants = Hash(String, String).new,
                                                          local_string_constants : Hash(String, String)? = nil,
                                                          meta_mappings : MetaMappings? = nil) : Array(ControllerInterfaceImplementation)
      implementations = [] of ControllerInterfaceImplementation
      file_constants = local_string_constants || extract_string_constants(source)
      walk_controller_interface_implementations(root, source, implementations, string_constants, file_constants, meta_mappings: meta_mappings)
      implementations
    end

    private def walk_classes(node : LibTreeSitter::TSNode,
                             source : String,
                             outer_prefixes : MappingPrefixes,
                             routes : Array(Route),
                             string_constants : Hash(String, String),
                             local_string_constants : Hash(String, String),
                             depth : Int32 = 0,
                             inert_annotations : Set(String)? = nil,
                             meta_mappings : MetaMappings? = nil)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      ty = Noir::TreeSitter.kotlin_node_type(node)
      if ty == "class_declaration" || ty == "object_declaration" || ty == "interface_declaration"
        process_class(node, source, outer_prefixes, [] of LibTreeSitter::TSNode, routes, string_constants, local_string_constants, depth, inert_annotations: inert_annotations, meta_mappings: meta_mappings)
        return
      end

      # Walk children in order so we can pair stray leading
      # `prefix_expression` annotation chunks (a tree-sitter-kotlin
      # quirk on top-level annotated classes) with the next class
      # declaration. The grammar sometimes parses
      # `@RestController @RequestMapping("/x") class Foo` as two
      # siblings — a prefix_expression carrying the annotations, and
      # a class_declaration without `modifiers`. Falling through
      # `each_named_child` would lose the class-level mapping prefix.
      pending = [] of LibTreeSitter::TSNode
      orphan_class : Tuple(String, MappingPrefixes)? = nil
      # Cursor-backed on wide nodes: indexing `ts_node_named_child(node, i)`
      # is O(i), so a flat ERROR node with tens of thousands of children
      # (a hostile string-template nest) walked quadratically.
      Noir::TreeSitter.each_named_child(node) do |child|
        case Noir::TreeSitter.kotlin_node_type(child)
        when "class_declaration", "object_declaration", "interface_declaration"
          process_class(child, source, outer_prefixes, pending, routes, string_constants, local_string_constants, depth + 1, inert_annotations: inert_annotations, meta_mappings: meta_mappings)
          orphan_class = recoverable_orphan_class(child, source, outer_prefixes, pending, string_constants, local_string_constants, meta_mappings)
          pending = [] of LibTreeSitter::TSNode
        when "prefix_expression"
          if recover_split_constructor_prefix(child, source, outer_prefixes, routes, string_constants, local_string_constants, meta_mappings) ||
             recover_infix_class_prefix(child, source, outer_prefixes, routes, string_constants, local_string_constants, meta_mappings)
            pending = [] of LibTreeSitter::TSNode
          else
            pending << child if prefix_expression_has_annotation?(child)
          end
          orphan_class = nil
        when "ERROR"
          if ctx = orphan_class
            class_name, class_prefixes = ctx
            collect_recovered_function_routes(child, source, class_name, class_prefixes, routes, string_constants, local_string_constants, meta_mappings)
          else
            walk_classes(child, source, outer_prefixes, routes, string_constants, local_string_constants, depth + 1, inert_annotations: inert_annotations, meta_mappings: meta_mappings)
          end
          pending = [] of LibTreeSitter::TSNode
          orphan_class = nil
        when "annotation"
          pending = [] of LibTreeSitter::TSNode unless orphan_class
        when "line_comment", "multiline_comment"
          # `@RequestMapping("/users") // base` puts the comment between
          # the stray annotations and their class; it must not cut them apart.
        when "call_expression"
          if ctx = orphan_class
            class_name, class_prefixes = ctx
            collect_recovered_function_routes(child, source, class_name, class_prefixes, routes, string_constants, local_string_constants, meta_mappings)
          else
            walk_classes(child, source, outer_prefixes, routes, string_constants, local_string_constants, depth + 1, inert_annotations: inert_annotations, meta_mappings: meta_mappings)
          end
          pending = [] of LibTreeSitter::TSNode
          orphan_class = nil
        else
          pending = [] of LibTreeSitter::TSNode
          orphan_class = nil
          walk_classes(child, source, outer_prefixes, routes, string_constants, local_string_constants, depth + 1, inert_annotations: inert_annotations, meta_mappings: meta_mappings)
        end
      end
    end

    private def recoverable_orphan_class(node : LibTreeSitter::TSNode,
                                         source : String,
                                         outer_prefixes : MappingPrefixes,
                                         pending : Array(LibTreeSitter::TSNode),
                                         string_constants : Hash(String, String),
                                         local_string_constants : Hash(String, String),
                                         meta_mappings : MetaMappings? = nil) : Tuple(String, MappingPrefixes)?
      return if class_body(node)
      return if feign_client?(node, source)
      return if abstract_type?(node, source)

      class_name = type_identifier_text(node, source)
      return if class_name.empty?

      {class_name, join_prefixes(outer_prefixes, class_mapping_prefixes(node, source, pending, string_constants, local_string_constants, meta_mappings))}
    end

    private def recover_split_constructor_prefix(node : LibTreeSitter::TSNode,
                                                 source : String,
                                                 outer_prefixes : MappingPrefixes,
                                                 routes : Array(Route),
                                                 string_constants : Hash(String, String),
                                                 local_string_constants : Hash(String, String),
                                                 meta_mappings : MetaMappings? = nil) : Bool
      text = Noir::TreeSitter.node_text(node, source)
      return false unless text.includes?(" constructor")
      return false unless text.includes?(" fun ")
      return false if text.match(/\babstract\s+class\b/)
      match = text.match(/\bclass\s+([A-Za-z_][A-Za-z0-9_]*)\b/)
      return false unless match

      class_prefixes = join_prefixes(outer_prefixes, split_constructor_prefixes(node, source, string_constants, local_string_constants, meta_mappings))
      collect_recovered_function_routes(node, source, match[1], class_prefixes, routes, string_constants, local_string_constants, meta_mappings)
      true
    end

    # tree-sitter-kotlin sometimes parses `@A @B("/x") class Foo { ... }`
    # followed by another class as nested `prefix_expression`s around an
    # `infix_expression` of `class`, `Foo` and a `lambda_literal` body,
    # with no ERROR node. Read the class from that shape so its methods
    # are not lost.
    private def recover_infix_class_prefix(node : LibTreeSitter::TSNode,
                                           source : String,
                                           outer_prefixes : MappingPrefixes,
                                           routes : Array(Route),
                                           string_constants : Hash(String, String),
                                           local_string_constants : Hash(String, String),
                                           meta_mappings : MetaMappings? = nil) : Bool
      infix = infix_class_expression(node, source)
      return false unless infix
      return true if collect_stray_annotations(node, source).any? { |entry| entry[0] == "FeignClient" }

      class_name = Noir::TreeSitter.node_text(LibTreeSitter.ts_node_named_child(infix, 1_u32), source)
      class_prefixes = join_prefixes(outer_prefixes, infix_class_mapping_prefixes(node, source, string_constants, local_string_constants, meta_mappings))
      collect_recovered_function_routes(
        LibTreeSitter.ts_node_named_child(infix, 2_u32), source, class_name,
        class_prefixes, routes, string_constants, local_string_constants, meta_mappings
      )
      true
    end

    # In this shape the annotations keep their `value_arguments`, so read
    # them like modifier annotations (`value =` / `path =` or positional).
    private def infix_class_mapping_prefixes(node : LibTreeSitter::TSNode,
                                             source : String,
                                             string_constants : Hash(String, String),
                                             local_string_constants : Hash(String, String),
                                             meta_mappings : MetaMappings? = nil) : MappingPrefixes
      unresolved = false
      unread_paths = Set(String).new
      composed_paths = [] of ComposedPrefix
      collect_stray_annotations(node, source).each do |entry|
        name, args = entry
        next if stray_composed_paths(name, args, source, string_constants, local_string_constants, meta_mappings, composed_paths)
        next unless ANNOTATION_VERBS.has_key?(name)
        paths = annotation_paths(args, source, string_constants, local_string_constants, unread_paths: unread_paths)
        return MappingPrefixes.new(paths, unread_paths: unread_paths) unless paths.empty?
        unresolved ||= unread_mapping_argument?(args, source, string_constants, local_string_constants)
      end
      composed_prefixes(composed_paths, unresolved, unread_paths)
    end

    private def split_constructor_prefixes(node : LibTreeSitter::TSNode,
                                           source : String,
                                           string_constants : Hash(String, String),
                                           local_string_constants : Hash(String, String),
                                           meta_mappings : MetaMappings? = nil) : MappingPrefixes
      unresolved = false
      unread_paths = Set(String).new
      composed_paths = [] of ComposedPrefix
      collect_stray_annotations(node, source).each do |entry|
        name, args = entry
        next if stray_composed_paths(name, args, source, string_constants, local_string_constants, meta_mappings, composed_paths)
        next unless ANNOTATION_VERBS.has_key?(name)
        next unless args
        buf = [] of String
        collect_string_values(args, source, buf, string_constants, local_string_constants, unread_paths: unread_paths)
        return MappingPrefixes.new(buf, unread_paths: unread_paths) unless buf.empty?
        unresolved ||= unread_mapping_argument?(args, source, string_constants, local_string_constants)
      end
      text = Noir::TreeSitter.node_text(node, source)
      if match = text.match(/@(?:[A-Za-z_][A-Za-z0-9_.]*\.)?RequestMapping\s*\(\s*"([^"]*)"/)
        return MappingPrefixes.new([match[1]])
      end
      composed_prefixes(composed_paths, unresolved, unread_paths)
    end

    private def process_class(node : LibTreeSitter::TSNode,
                              source : String,
                              outer_prefixes : MappingPrefixes,
                              pending : Array(LibTreeSitter::TSNode),
                              routes : Array(Route),
                              string_constants : Hash(String, String),
                              local_string_constants : Hash(String, String),
                              depth : Int32 = 0,
                              inert_annotations : Set(String)? = nil,
                              meta_mappings : MetaMappings? = nil)
      class_name = type_identifier_text(node, source)

      # `@FeignClient` (Spring Cloud) interfaces declare OUTBOUND remote
      # client calls with the same `@*Mapping` annotations a controller
      # uses — they are not server routes, so skip the whole declaration
      # to avoid emitting phantom inbound endpoints.
      return if feign_client?(node, source)

      prefixes = join_prefixes(outer_prefixes, class_mapping_prefixes(node, source, pending, string_constants, local_string_constants, meta_mappings))
      # An interface function has no body; the implementing class supplies the handler.
      has_handler = !interface_decl?(node, source)
      # An abstract base is mapped only through a concrete subclass, under
      # that subclass's prefix (the inherited-route index).
      skip_functions = has_handler && (abstract_type?(node, source) || spring6_non_controller?(node, source, pending, inert_annotations))

      if body = class_body(node)
        Noir::TreeSitter.each_named_child(body) do |member|
          case Noir::TreeSitter.kotlin_node_type(member)
          when "function_declaration"
            next if skip_functions
            collect_function_routes(member, source, class_name, prefixes, routes, string_constants, local_string_constants, has_handler, meta_mappings)
          when "class_declaration", "object_declaration", "interface_declaration"
            walk_classes(member, source, prefixes, routes, string_constants, local_string_constants, depth + 1, inert_annotations: inert_annotations, meta_mappings: meta_mappings)
          end
        end
      end
    end

    # Spring 6 maps only `@Controller` beans: directly, through a
    # meta-annotation, or up the type hierarchy. A class is surely not one
    # when every annotation on it is in `inert` (nil when the build is not
    # known to be Spring 6). Classes read off the grammar's error-recovery
    # shapes are left alone.
    #
    # Every declared supertype is treated as a possible controller supertype.
    private def spring6_non_controller?(decl : LibTreeSitter::TSNode,
                                        source : String,
                                        pending : Array(LibTreeSitter::TSNode),
                                        inert : Set(String)?) : Bool
      return false unless inert && Noir::TreeSitter.kotlin_node_type(decl) == "class_declaration"
      return false if abstract_type?(decl, source) || declares_supertype?(decl, source)
      only_annotated_with?(decl, source, pending, inert)
    end

    private def walk_interface_routes(node : LibTreeSitter::TSNode,
                                      source : String,
                                      routes : Hash(String, Array(Route)),
                                      string_constants : Hash(String, String),
                                      local_string_constants : Hash(String, String),
                                      depth : Int32 = 0,
                                      meta_mappings : MetaMappings? = nil)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      # Interfaces and abstract base classes both declare routes a concrete
      # controller inherits; an abstract class may also nest a controller.
      interface = interface_decl?(node, source)
      if interface || (Noir::TreeSitter.kotlin_node_type(node) == "class_declaration" && abstract_type?(node, source))
        return if feign_client?(node, source)
        interface_name = type_identifier_text(node, source)
        unless interface_name.empty?
          class_prefixes = class_mapping_prefixes(node, source, [] of LibTreeSitter::TSNode, string_constants, local_string_constants, meta_mappings)
          if body = class_body(node)
            Noir::TreeSitter.each_named_child(body) do |member|
              next unless Noir::TreeSitter.kotlin_node_type(member) == "function_declaration"
              collect_function_routes(member, source, interface_name, class_prefixes, routes[interface_name], string_constants, local_string_constants,
                meta_mappings: meta_mappings)
            end
          end
        end
        return if interface
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        walk_interface_routes(child, source, routes, string_constants, local_string_constants, depth + 1, meta_mappings)
      end
    end

    private def walk_controller_interface_implementations(node : LibTreeSitter::TSNode,
                                                          source : String,
                                                          implementations : Array(ControllerInterfaceImplementation),
                                                          string_constants : Hash(String, String),
                                                          local_string_constants : Hash(String, String),
                                                          depth : Int32 = 0,
                                                          meta_mappings : MetaMappings? = nil)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      if Noir::TreeSitter.kotlin_node_type(node) == "class_declaration" && !interface_decl?(node, source)
        interface_names = implemented_interface_names(node, source)
        if !interface_names.empty? && spring_controller_class?(node, source)
          class_name = type_identifier_text(node, source)
          mapping = class_mapping_prefixes(node, source, [] of LibTreeSitter::TSNode, string_constants, local_string_constants, meta_mappings)
          mapping.paths.each do |class_prefix|
            implementations << ControllerInterfaceImplementation.new(
              class_name, interface_names, class_prefix, Noir::TreeSitter.node_start_row(node), mapping.unread?(class_prefix)
            )
          end
        end
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        walk_controller_interface_implementations(child, source, implementations, string_constants, local_string_constants, depth + 1, meta_mappings)
      end
    end

    private def interface_decl?(decl : LibTreeSitter::TSNode, source : String) : Bool
      return false unless Noir::TreeSitter.kotlin_node_type(decl) == "class_declaration" ||
                          Noir::TreeSitter.kotlin_node_type(decl) == "interface_declaration"
      return true if Noir::TreeSitter.kotlin_node_type(decl) == "interface_declaration"
      Noir::TreeSitter.node_text(decl, source).matches?(/\binterface\s+[A-Za-z_][A-Za-z0-9_]*/)
    end

    private def spring_controller_class?(decl : LibTreeSitter::TSNode, source : String) : Bool
      found = false
      each_annotation(decl, source) do |name, _args, _line|
        found = true if name == "Controller" || name == "RestController"
      end
      found
    end

    private def implemented_interface_names(decl : LibTreeSitter::TSNode, source : String) : Array(String)
      names = [] of String
      Noir::TreeSitter.each_named_child(decl) do |child|
        next unless Noir::TreeSitter.kotlin_node_type(child).includes?("delegation")
        # Kotlin represents implemented interfaces as a bare `user_type`
        # delegation specifier and a superclass as a constructor invocation
        # (`BaseController()`); an abstract superclass's routes are inherited
        # the same way.
        Noir::TreeSitter.each_named_child(child) do |sub|
          case Noir::TreeSitter.kotlin_node_type(sub)
          when "user_type"
            name = leaf_type_name(sub, source)
          when "constructor_invocation"
            name = Noir::TreeSitter.first_named_child(sub).try { |type| leaf_type_name(type, source) } || ""
          else
            next
          end
          names << name unless name.empty? || names.includes?(name)
        end
      end
      names
    end

    private def collect_recovered_function_routes(node : LibTreeSitter::TSNode,
                                                  source : String,
                                                  class_name : String,
                                                  class_prefixes : MappingPrefixes,
                                                  routes : Array(Route),
                                                  string_constants : Hash(String, String),
                                                  local_string_constants : Hash(String, String),
                                                  meta_mappings : MetaMappings? = nil,
                                                  depth : Int32 = 0)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH
      if Noir::TreeSitter.kotlin_node_type(node) == "function_declaration"
        collect_function_routes(node, source, class_name, class_prefixes, routes, string_constants, local_string_constants, meta_mappings: meta_mappings)
        return
      end

      Noir::TreeSitter.each_named_child(node) do |child|
        collect_recovered_function_routes(child, source, class_name, class_prefixes, routes, string_constants, local_string_constants, meta_mappings, depth + 1)
      end
    end

    # True when the class/interface declaration carries a `@FeignClient`
    # annotation (Spring Cloud declarative HTTP client). Such a type's
    # `@*Mapping` methods describe outbound calls, not server routes.
    private def feign_client?(decl : LibTreeSitter::TSNode, source : String) : Bool
      found = false
      each_annotation(decl, source) do |name, _args, _line|
        found = true if name == "FeignClient"
      end
      found
    end

    # Detect whether a `prefix_expression` node carries annotations
    # — used to recognise the stray-annotation tree-sitter-kotlin
    # quirk where top-level `@A @B class Foo` parses with the
    # annotations as a sibling of `class_declaration`.
    private def prefix_expression_has_annotation?(node : LibTreeSitter::TSNode) : Bool
      Noir::TreeSitter.each_named_child(node) do |child|
        ty = Noir::TreeSitter.kotlin_node_type(child)
        return true if ty == "annotation"
        return true if ty == "prefix_expression" && prefix_expression_has_annotation?(child)
      end
      false
    end

    # Called when the path reader returned no values. A missing argument,
    # condition-only mapping or an explicitly empty literal needs no prefix.
    private def unread_mapping_argument?(args : LibTreeSitter::TSNode?, source : String, constants, local_constants) : Bool
      return false unless args
      Noir::TreeSitter.each_named_child(args) do |arg|
        if Noir::TreeSitter.kotlin_node_type(arg) == "value_argument"
          kind, key, node = classify_value_argument(arg, source)
          next if kind == :keyword && !key.in?("value", "path")
          next unless node
          return true if kind == :bare_identifier && !local_constants.has_key?(key)
        else
          node = arg
        end
        next if Noir::TreeSitter.kotlin_node_type(node) == "collection_literal" && LibTreeSitter.ts_node_named_child_count(node) == 0
        return true if resolve_string_value(node, source, constants, local_constants).nil?
      end
      false
    end

    # The class body is a `class_body` named child (not exposed as a
    # `body` field by this grammar version).
    private def class_body(decl : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      if Noir::TreeSitter.node_type?(decl, "call_expression")
        Noir::TreeSitter.each_named_arg(decl) do |suffix|
          next unless Noir::TreeSitter.node_type?(suffix, "call_suffix")
          Noir::TreeSitter.each_named_arg(suffix) do |part|
            next unless Noir::TreeSitter.node_type?(part, "annotated_lambda")
            Noir::TreeSitter.each_named_arg(part) do |body|
              next unless Noir::TreeSitter.node_type?(body, "lambda_literal")
              Noir::TreeSitter.each_named_arg(body) do |statements|
                return statements if Noir::TreeSitter.node_type?(statements, "statements")
              end
            end
          end
        end
        return
      end
      count = LibTreeSitter.ts_node_named_child_count(decl)
      count.times do |i|
        child = LibTreeSitter.ts_node_named_child(decl, i.to_u32)
        return child if Noir::TreeSitter.kotlin_node_type(child) == "class_body"
        if Noir::TreeSitter.node_type?(decl, "infix_expression") && Noir::TreeSitter.node_type?(child, "lambda_literal")
          Noir::TreeSitter.each_named_arg(child) do |body|
            return body if Noir::TreeSitter.node_type?(body, "statements")
          end
        end
      end
      nil
    end

    # Every path of the class-level mapping (`@RequestMapping(["/v1", "/v2"])`
    # maps each method under both), or `[""]` when there is none.
    private def class_mapping_prefixes(class_decl : LibTreeSitter::TSNode,
                                       source : String,
                                       stray_annotation_nodes : Array(LibTreeSitter::TSNode) = [] of LibTreeSitter::TSNode,
                                       string_constants = Hash(String, String).new,
                                       local_string_constants = Hash(String, String).new,
                                       meta_mappings : MetaMappings? = nil) : MappingPrefixes
      unresolved = false
      unread_paths = Set(String).new
      each_annotation(class_decl, source) do |name, args|
        if ANNOTATION_VERBS.has_key?(name)
          paths = annotation_paths(args, source, string_constants, local_string_constants, unread_paths: unread_paths)
        elsif composed = composed_class_paths(name, args, source, string_constants, local_string_constants, meta_mappings)
          paths = composed.paths
          unread_paths.concat(composed.unread_paths)
          unresolved ||= composed.unread
        else
          next
        end
        return MappingPrefixes.new(paths.uniq, unread_paths: unread_paths) unless paths.empty?
        unresolved ||= unread_mapping_argument?(args, source, string_constants, local_string_constants)
      end

      # Fall back to stray-annotation chunks (top-level
      # `@RequestMapping("/x")` siblings of the class declaration —
      # tree-sitter-kotlin quirk on the first annotated class in a
      # file). The argument node here is a `parenthesized_expression`
      # rather than a `value_arguments`, so we collect string literals
      # directly.
      composed_paths = [] of ComposedPrefix
      stray_annotation_nodes.each do |stray|
        collect_stray_annotations(stray, source).each do |entry|
          name, args = entry
          next if stray_composed_paths(name, args, source, string_constants, local_string_constants, meta_mappings, composed_paths)
          next unless ANNOTATION_VERBS.has_key?(name)
          next unless args
          buf = [] of String
          collect_string_values(args, source, buf, string_constants, local_string_constants, unread_paths: unread_paths)
          return MappingPrefixes.new(buf.uniq, unread_paths: unread_paths) unless buf.empty?
          unresolved ||= unread_mapping_argument?(args, source, string_constants, local_string_constants)
        end
      end
      composed_prefixes(composed_paths, unresolved, unread_paths)
    end

    # `MAX_CLASS_PREFIXES` bounds the product of nested multi-path mappings.
    MAX_CLASS_PREFIXES = 64

    # Every outer prefix joined with every class path, deduplicated.
    private def join_prefixes(outer_prefixes : MappingPrefixes, prefixes : MappingPrefixes) : MappingPrefixes
      joined = [] of String
      unread_paths = Set(String).new
      outer_prefixes.paths.each do |outer|
        prefixes.paths.each do |prefix|
          path = Noir::URLPath.join_absorbing(outer, prefix)
          unread_paths << path if outer_prefixes.unread?(outer) || prefixes.unread?(prefix)
          joined << path unless joined.includes?(path)
          return MappingPrefixes.new(joined, unread_paths: unread_paths) if joined.size >= MAX_CLASS_PREFIXES
        end
      end
      MappingPrefixes.new(joined, unread_paths: unread_paths)
    end

    private def collect_stray_annotations(node : LibTreeSitter::TSNode, source : String) : Array(Tuple(String, LibTreeSitter::TSNode?))
      result = [] of Tuple(String, LibTreeSitter::TSNode?)
      each_stray_annotation(node, source) { |name, args, _| result << {simple_annotation_name(name), args} }
      result
    end

    # A prefix-expression annotation can carry its arguments in a sibling.
    private def each_stray_annotation(node, source, &block : String, LibTreeSitter::TSNode?, Int32 ->) : Nil
      TreeSitter.each_named_child(node) do |child|
        case TreeSitter.node_type(child)
        when "annotation"
          if entry = annotation_name_and_args(child, source)
            block.call(entry[0], entry[1] || parenthesized_args_following(node, child), TreeSitter.node_start_row(child))
          end
        when "prefix_expression"
          each_stray_annotation(child, source, &block)
        end
      end
    end

    # When an annotation parses as `@Foo` followed by a separate
    # `parenthesized_expression` (the stray-annotation quirk), grab
    # the matching `parenthesized_expression` sibling so we can
    # surface it as the annotation's argument node. Returns nil when
    # no such sibling is present (the no-args annotation case).
    private def parenthesized_args_following(parent : LibTreeSitter::TSNode,
                                             ann_node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      seen = false
      result : LibTreeSitter::TSNode? = nil
      Noir::TreeSitter.each_named_child(parent) do |sibling|
        if seen
          result = sibling if Noir::TreeSitter.kotlin_node_type(sibling) == "parenthesized_expression"
          if Noir::TreeSitter.node_type?(sibling, "infix_expression")
            first = Noir::TreeSitter.first_named_arg(sibling)
            result = first if first && Noir::TreeSitter.node_type?(first, "parenthesized_expression")
          end
          break
        end
        seen = true if sibling == ann_node
      end
      result
    end

    private def collect_function_routes(func : LibTreeSitter::TSNode,
                                        source : String,
                                        class_name : String,
                                        class_prefixes : MappingPrefixes,
                                        routes : Array(Route),
                                        string_constants : Hash(String, String),
                                        local_string_constants : Hash(String, String),
                                        has_handler : Bool = true,
                                        meta_mappings : MetaMappings? = nil)
      method_name = function_name(func, source)
      signature_line = has_handler ? function_name_row(func) : nil

      each_annotation(func, source) do |ann_name, args, ann_line|
        meta = ANNOTATION_VERBS.has_key?(ann_name) ? nil : meta_mappings.try &.[ann_name]?
        next unless meta || ANNOTATION_VERBS.has_key?(ann_name)
        verb_default = meta ? meta.verb : ANNOTATION_VERBS[ann_name]?

        unread_paths = Set(String).new
        use = meta && resolve_meta_use(meta, args, source, string_constants, local_string_constants)
        if use
          paths = use.paths
          unread_paths = use.unread
          missing = use.unresolved
        else
          paths = meta ? meta.paths : annotation_paths(args, source, string_constants, local_string_constants, unread_paths: unread_paths)
          missing = paths.empty? && unread_mapping_argument?(args, source, string_constants, local_string_constants)
        end
        paths = [""] if paths.empty?

        verbs =
          if verb_default
            [verb_default]
          else
            methods = use ? use.methods : meta ? meta.methods : annotation_methods(args, source)
            # Spring maps a method-less `@RequestMapping` to every verb.
            methods.empty? ? ["ANY"] : methods
          end

        class_prefixes.paths.each do |class_prefix|
          paths.each do |path|
            full = Noir::URLPath.join_absorbing(class_prefix, path)
            unread = missing || class_prefixes.unread?(class_prefix) || unread_paths.includes?(path)
            verbs.each do |verb|
              routes << Route.new(verb, full, class_name, method_name, ann_line, signature_line: signature_line, prefix_unresolved: unread, declaration_byte: LibTreeSitter.ts_node_start_byte(func))
            end
          end
        end
      end
    end
  end
end
