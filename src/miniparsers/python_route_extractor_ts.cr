require "../ext/tree_sitter/tree_sitter"
require "./extraction_result_cache"

module Noir
  # Tree-sitter-backed Python route decorator extractor. It parses the
  # whole source once and walks the resulting AST, which handles:
  #
  #   * decorators split across multiple lines
  #   * paths / methods containing commas, brackets, or nested quotes
  #   * precise `def`/`class` line discovery without a forward-scanning heuristic
  module TreeSitterPythonRouteExtractor
    extend self

    # `query` (RFC 10008) recognizes `@<var>.query("/path")` shortcut
    # decorators (Flask/Werkzeug shipped this; other decorator-based
    # frameworks fall through harmlessly if they never define it).
    HTTP_METHODS = %w[get post put patch delete head options trace connect query]

    # Hide literal examples without discarding executable code on the same
    # line. Byte offsets and line breaks stay aligned with the original.
    # F-string interpolations remain visible because they execute code.
    # Single-line call arguments stay intact so route prefixes keep their values.
    def mask_triple_quoted_strings(source : String, strip_comments : Bool = false) : String
      return source unless source.includes?("\"\"\"") || source.includes?("'''") || (strip_comments && source.includes?('#'))

      ranges = [] of Tuple(Int32, Int32)
      Noir::TreeSitter.parse_python(source) do |root|
        Noir::TreeSitter.walk(root) do |node|
          kind = Noir::TreeSitter.node_type(node)
          next unless kind == "string" || (strip_comments && kind == "comment")
          from = LibTreeSitter.ts_node_start_byte(node).to_i
          to = LibTreeSitter.ts_node_end_byte(node).to_i
          if kind == "string"
            head = source.byte_slice(from, Math.min(to - from, 6)).scrub
            next unless head.matches?(/\A(?:[rRuUbBfF]|[rR][bBfF]|[bBfF][rR])?(?:"""|''')/)
            if LibTreeSitter.ts_node_start_point(node).row == LibTreeSitter.ts_node_end_point(node).row
              parent = LibTreeSitter.ts_node_parent(node)
              while Noir::TreeSitter.node_type(parent).in?("concatenated_string", "parenthesized_expression")
                parent = LibTreeSitter.ts_node_parent(parent)
              end
              next if Noir::TreeSitter.node_type(parent).in?("argument_list", "keyword_argument")
            end
            if head[0..1].downcase.includes?('f')
              offset = from
              Noir::TreeSitter.each_named_child(node) do |child|
                next unless Noir::TreeSitter.node_type(child) == "interpolation"
                start = LibTreeSitter.ts_node_start_byte(child).to_i
                ranges << {offset, start} if offset < start
                offset = LibTreeSitter.ts_node_end_byte(child).to_i
              end
              ranges << {offset, to} if offset < to
              next
            end
          end
          ranges << {from, to}
        end
      end
      return source if ranges.empty?

      ranges.sort_by!(&.[0])
      String.build(source.bytesize) do |io|
        offset = 0
        ranges.each do |from, to|
          io << source.byte_slice(offset, from - offset)
          source.to_slice[from...to].each do |byte|
            io.write_byte(byte.in?('\n'.ord, '\r'.ord) ? byte : ' '.ord.to_u8)
          end
          offset = to
        end
        io << source.byte_slice(offset)
      end
    end

    # A `@<router>.route(...)` or `@<router>.<method>(...)` decorator, paired
    # with the `def`/`class` it applies to.
    struct Decoration
      getter router_name : String
      getter attribute_name : String # "route", "get", "post", ...
      getter path : String
      getter methods : Array(String)
      getter decorator_line : Int32 # 0-based line number of the decorator
      getter def_line : Int32       # 0-based line of the def/class (-1 if none found)
      getter def_name : String      # name of the def/class (empty if not found)
      getter paths : Array(String)  # every path; `path` is the first (Odoo/Bottle accept a list)
      # Every keyword argument: string literals decoded, anything else as
      # source text (`auth="user"` → "user", `csrf=False` → "False").
      getter keywords : Hash(String, String)
      # The function a path came wrapped in (`route(org_scoped_rule("/x"))`
      # → "org_scoped_rule"; `path` is "/x"), empty for a literal path. Only
      # set when the caller asks for `rule_wrappers`: whether the wrapper
      # serves its argument unchanged is for the caller to judge from the
      # wrapper's definition.
      getter rule_wrapper : String
      # 0-based rows of the functions enclosing the decorated definition, innermost first.
      getter scope_rows : Array(Int32)

      def initialize(@router_name, @attribute_name, @path, @methods, @decorator_line, @def_line, @def_name,
                     @paths = [@path], @keywords = {} of String => String, @rule_wrapper = "",
                     @scope_rows = [] of Int32)
      end
    end

    # A `name = (module.)?Blueprint(url_prefix="...")` declaration.
    struct BlueprintDecl
      getter name : String
      getter prefix : String
      getter line : Int32

      def initialize(@name, @prefix, @line)
      end
    end

    record AttributeCall, attribute : String, args : Array(String), keywords : Hash(String, String),
      literals : Set(String) = Set(String).new, receiver : String = ""

    # Process-wide memo: same CodeLocator source buffer is often fed to
    # decorations + blueprints (and to multiple framework analyzers).
    @@decoration_memo = Hash(UInt64, Array(Decoration)).new
    @@blueprint_memo = Hash(UInt64, Array(BlueprintDecl)).new
    @@request_param_memo = Hash(UInt64, Array(Tuple(String, String))).new
    @@module_string_memo = Hash(UInt64, Hash(String, String)).new
    @@attribute_call_memo = Hash(UInt64, Array(AttributeCall)).new
    @@request_alias_pattern_memo = Hash(Tuple(String, String?), Regex).new
    @@memo_mutex = Mutex.new

    ExtractionResultCache.register_clearer do
      @@memo_mutex.synchronize do
        @@decoration_memo.clear
        @@blueprint_memo.clear
        @@request_param_memo.clear
        @@module_string_memo.clear
        @@attribute_call_memo.clear
        @@request_alias_pattern_memo.clear
      end
    end

    # Parses `source` and returns every route decoration found.
    #
    # `router_names` optionally restricts which variable names count as
    # routers; `nil` accepts any identifier.
    #
    # `extra_attributes` optionally widens the set of decorator attribute
    # names that count as a route. Each entry maps an attribute name
    # (e.g. `"websocket"`) to the HTTP method the synthesised endpoint
    # should carry (Quart's `@app.websocket` is emitted as `GET` so the
    # downstream pipeline keeps treating it as an HTTP-shaped endpoint;
    # the caller flips `protocol = "ws"` based on `attribute_name`).
    #
    # `bare_route` also accepts an unqualified `@route(...)` (Odoo's
    # `from odoo.http import route`); it yields an empty `router_name`.
    #
    # `pathless` keeps a decorator that names no path (Frappe's
    # `@frappe.whitelist()`, whose URL comes from the module); its `path`
    # is empty.
    #
    # `bare_routers` names identifiers that are route decorators themselves,
    # called or not: FastHTML's `@rt("/x")` and a path-less `@rt` (its
    # `path` is empty; the URL comes from the function name).
    def extract_decorations(source : String,
                            router_names : Array(String)? = nil,
                            extra_attributes : Hash(String, String)? = nil,
                            bare_route : Bool = false,
                            pathless : Bool = false,
                            bare_routers : Array(String)? = nil) : Array(Decoration)
      return [] of Decoration unless source.includes?('@')

      tag = decoration_options_tag(router_names, extra_attributes)
      tag += "|bare" if bare_route
      tag += "|pathless" if pathless
      tag += "|br=#{bare_routers.join(",")}" if bare_routers
      key = ExtractionResultCache.key(source, "decorations", tag)
      ExtractionResultCache.fetch(@@decoration_memo, key, mutex: @@memo_mutex) do
        results = [] of Decoration
        Noir::TreeSitter.parse_python(source) do |root|
          extract_decorations_from(root, source, router_names, extra_attributes, results, bare_route, pathless, bare_routers)
        end
        results
      end
    end

    # Same as `extract_decorations` but reuses a pre-parsed root so a
    # caller that also needs blueprints (Flask/Quart/Sanic) pays for one
    # tree-sitter parse instead of two.
    def extract_decorations_from(root : LibTreeSitter::TSNode,
                                 source : String,
                                 router_names : Array(String)? = nil,
                                 extra_attributes : Hash(String, String)? = nil,
                                 results : Array(Decoration) = [] of Decoration,
                                 bare_route : Bool = false,
                                 pathless : Bool = false,
                                 bare_routers : Array(String)? = nil,
                                 rule_wrappers : Bool = false) : Array(Decoration)
      strings = cached_module_strings(root, source)
      string_lists = module_string_lists(root, source, strings)
      Noir::TreeSitter.walk(root) do |node|
        next unless Noir::TreeSitter.node_type(node) == "decorated_definition"
        collect_decorations(node, source, router_names, extra_attributes, results, bare_route, pathless, bare_routers,
          rule_wrappers, strings, string_lists)
      end
      results
    end

    # Returns every `Blueprint(...)` assignment under `root` that
    # matches one of `module_names` or a bare `Blueprint`.
    #
    # `module_names` is the list of module prefixes allowed before
    # `.Blueprint` (e.g. `["flask"]`). A bare `Blueprint` call, or one
    # named `<Prefix>Blueprint`, is always accepted.
    #
    # Two assignment shapes count: bare `name = Blueprint(...)` and
    # qualified `name = <module>.Blueprint(...)`. The module is read as
    # full text from any node, so dotted prefixes like
    # `my_pkg.flask.Blueprint(...)` (an `attribute`, not an identifier)
    # still match.
    def extract_blueprints_from(root : LibTreeSitter::TSNode,
                                source : String,
                                module_names : Array(String),
                                results : Array(BlueprintDecl) = [] of BlueprintDecl) : Array(BlueprintDecl)
      allowed = module_names.to_set
      strings = cached_module_strings(root, source)
      Noir::TreeSitter.walk(root) do |node|
        next unless Noir::TreeSitter.node_type(node) == "assignment"
        name_node = Noir::TreeSitter.field(node, "left")
        call_node = Noir::TreeSitter.field(node, "right")
        next unless name_node && call_node
        next unless Noir::TreeSitter.node_type(name_node) == "identifier"
        next unless Noir::TreeSitter.node_type(call_node) == "call"
        function = Noir::TreeSitter.field(call_node, "function")
        next unless function

        case Noir::TreeSitter.node_type(function)
        when "identifier"
          # `ends_with?` also takes in-repo subclasses (`class IndicoBlueprint(Blueprint)`)
          # whose constructor keeps Flask's `url_prefix=`. fastopenapi's
          # `FlaskRouter()` is a blueprint-like router too: its routes are
          # mounted under the prefix of `include_router(router, prefix=...)`.
          callee = Noir::TreeSitter.node_text(function, source)
          next unless callee.ends_with?("Blueprint") || callee == "FlaskRouter"
        when "attribute"
          module_node = Noir::TreeSitter.field(function, "object")
          attr_node = Noir::TreeSitter.field(function, "attribute")
          next unless module_node && attr_node
          next unless Noir::TreeSitter.node_type(attr_node) == "identifier"
          next unless Noir::TreeSitter.node_text(attr_node, source) == "Blueprint"
          next unless allowed.includes?(Noir::TreeSitter.node_text(module_node, source))
        else
          next
        end

        name = Noir::TreeSitter.node_text(name_node, source)
        prefix = extract_url_prefix(call_node, source, strings) || ""
        results << BlueprintDecl.new(name, prefix, Noir::TreeSitter.node_start_row(name_node))
      end
      results
    end

    # One parse → decorations + blueprints. Preferred entry for adapters
    # that need both (Flask, Quart, Sanic); result arrays are also
    # published into the individual memos so a later solo call hits.
    def extract_decorations_and_blueprints(source : String,
                                           module_names : Array(String),
                                           router_names : Array(String)? = nil,
                                           extra_attributes : Hash(String, String)? = nil,
                                           rule_wrappers : Bool = false) : Tuple(Array(Decoration), Array(BlueprintDecl))
      unless source.includes?('@') || source.includes?("Blueprint") || source.includes?("FlaskRouter")
        return {[] of Decoration, [] of BlueprintDecl}
      end

      deco_tag = decoration_options_tag(router_names, extra_attributes)
      deco_tag += "|rw" if rule_wrappers
      bp_tag = module_names.join(",")
      deco_key = ExtractionResultCache.key(source, "decorations", deco_tag)
      bp_key = ExtractionResultCache.key(source, "blueprints", bp_tag)

      cached_deco = nil.as(Array(Decoration)?)
      cached_bp = nil.as(Array(BlueprintDecl)?)
      @@memo_mutex.synchronize do
        cached_deco = @@decoration_memo[deco_key]?
        cached_bp = @@blueprint_memo[bp_key]?
      end
      return {cached_deco, cached_bp} if cached_deco && cached_bp

      decorations = cached_deco || [] of Decoration
      blueprints = cached_bp || [] of BlueprintDecl
      Noir::TreeSitter.parse_python(source) do |root|
        extract_decorations_from(root, source, router_names, extra_attributes, decorations, rule_wrappers: rule_wrappers) unless cached_deco
        extract_blueprints_from(root, source, module_names, blueprints) unless cached_bp
      end

      @@memo_mutex.synchronize do
        decorations = ExtractionResultCache.store_capped(@@decoration_memo, deco_key, decorations)
        blueprints = ExtractionResultCache.store_capped(@@blueprint_memo, bp_key, blueprints)
      end

      {decorations, blueprints}
    end

    private def decoration_options_tag(router_names : Array(String)?,
                                       extra_attributes : Hash(String, String)?) : String
      routers = router_names ? router_names.sort.join(",") : "*"
      extras = if extra_attributes && !extra_attributes.empty?
                 extra_attributes.to_a.sort_by!(&.first).map { |k, v| "#{k}=#{v}" }.join("&")
               else
                 ""
               end
      "#{routers}|#{extras}"
    end

    REQUEST_PARAM_ATTRIBUTES = {"query_params" => "query", "headers" => "header", "cookies" => "cookie"}

    # Request/dict reads are AST expressions: examples in strings and
    # comments must not become parameters. Cache each handler's result.
    def extract_request_params(source : String, name : String, *, dictionary : Bool = false,
                               direct_json_method : String? = nil) : Array(Tuple(String, String))
      return [] of Tuple(String, String) unless source.includes?(name)

      key = ExtractionResultCache.key(source, "request_params:#{dictionary}:#{name}:#{direct_json_method}")
      ExtractionResultCache.fetch(@@request_param_memo, key, @@memo_mutex) do
        json = [] of Tuple(String, String)
        attributes = [] of Tuple(String, String)
        dicts = Set(String).new
        request_names = nil.as(Set(String)?)
        aliases = nil.as(Hash(String, String)?)
        dicts << name if dictionary
        Noir::TreeSitter.parse_python(source) do |root|
          strings = NO_STRINGS
          strings_loaded = false
          if !dictionary && request_alias_assignment?(source, name, direct_json_method)
            known_names = Set(String).new
            known_names << name
            known_aliases = {} of String => String
            invalid_aliases = Set(String).new
            Noir::TreeSitter.walk(root) do |node|
              next unless Noir::TreeSitter.node_type(node) == "assignment"
              left = Noir::TreeSitter.field(node, "left") || next
              right = Noir::TreeSitter.field(node, "right") || next
              next unless Noir::TreeSitter.node_type(left) == "identifier"
              right = Noir::TreeSitter.first_named_child(right) || next if Noir::TreeSitter.node_type(right) == "await"
              left_name = Noir::TreeSitter.node_text(left, source)
              next if invalid_aliases.includes?(left_name)
              if left_name != name &&
                 (known_names.includes?(left_name) || dicts.includes?(left_name) || known_aliases.has_key?(left_name))
                known_names.delete(left_name)
                dicts.delete(left_name)
                known_aliases.delete(left_name)
                invalid_aliases << left_name
                next
              end
              case Noir::TreeSitter.node_type(right)
              when "identifier"
                known_names << left_name if known_names.includes?(Noir::TreeSitter.node_text(right, source))
              when "attribute"
                receiver = Noir::TreeSitter.field(right, "object") || next
                method = Noir::TreeSitter.field(right, "attribute") || next
                next unless known_names.includes?(Noir::TreeSitter.node_text(receiver, source))
                attr_name = Noir::TreeSitter.node_text(method, source)
                if attr_name == "json"
                  dicts << left_name
                elsif type = REQUEST_PARAM_ATTRIBUTES[attr_name]?
                  known_aliases[left_name] = type
                end
              when "call"
                function = Noir::TreeSitter.field(right, "function") || next
                next unless Noir::TreeSitter.node_type(function) == "attribute"
                receiver = Noir::TreeSitter.field(function, "object") || next
                method = Noir::TreeSitter.field(function, "attribute") || next
                next unless known_names.includes?(Noir::TreeSitter.node_text(receiver, source))
                method_name = Noir::TreeSitter.node_text(method, source)
                if method_name == "json" || direct_json_method == method_name
                  dicts << left_name
                elsif type = REQUEST_PARAM_ATTRIBUTES[method_name]?
                  known_aliases[left_name] = type
                end
              end
            end
            request_names = known_names
            aliases = known_aliases
          end

          Noir::TreeSitter.walk(root) do |node|
            method = ""
            case Noir::TreeSitter.node_type(node)
            when "subscript"
              receiver = Noir::TreeSitter.field(node, "value")
              argument = Noir::TreeSitter.field(node, "subscript")
            when "call"
              function = Noir::TreeSitter.field(node, "function") || next
              next unless Noir::TreeSitter.node_type(function) == "attribute"
              attr = Noir::TreeSitter.field(function, "attribute") || next
              method = Noir::TreeSitter.node_text(attr, source)
              next unless method.in?("get", "getlist", "pop", "__getitem__")
              receiver = Noir::TreeSitter.field(function, "object")
              args = Noir::TreeSitter.field(node, "arguments") || next
              argument = request_key_argument(args, source)
            else
              next
            end
            next unless receiver && argument
            type = request_param_type(receiver, source, name, dicts, request_names, aliases, dictionary, direct_json_method) || next
            param = request_param_key(argument, source)
            if param.nil? && request_param_key_is_name(argument, source)
              unless strings_loaded
                strings = cached_module_strings(root, source)
                strings_loaded = true
              end
              param = request_param_key(argument, source, strings)
            end
            next unless param
            next if type == "json" && method == "getlist"
            (type == "json" ? json : attributes) << {param, type}
          end
        end
        json.concat(attributes).uniq!
      end
    end

    private def request_key_argument(arguments : LibTreeSitter::TSNode, source : String) : LibTreeSitter::TSNode?
      first = nil.as(LibTreeSitter::TSNode?)
      keyword_key = nil.as(LibTreeSitter::TSNode?)
      Noir::TreeSitter.each_named_arg(arguments) do |argument|
        first ||= argument
        next unless Noir::TreeSitter.node_type(argument) == "keyword_argument"
        key = Noir::TreeSitter.field(argument, "name") || next
        keyword_key = argument if Noir::TreeSitter.node_text(key, source) == "key"
      end
      if first
        Noir::TreeSitter.node_type(first) == "keyword_argument" ? keyword_key || first : first
      end
    end

    private def request_alias_assignment?(source : String, name : String, direct_json_method : String?) : Bool
      return false unless name.matches?(/\A[A-Za-z_]\w*\z/)

      key = {name, direct_json_method}
      pattern = @@memo_mutex.synchronize do
        @@request_alias_pattern_memo[key]? || begin
          attributes = ["json", "query_params", "headers", "cookies"]
          if direct_json_method && direct_json_method.matches?(/\A[A-Za-z_]\w*\z/)
            attributes << direct_json_method
          end
          attribute_pattern = attributes.join("|")
          compiled = Regex.new("(?m)^\\s*[A-Za-z_]\\w*\\s*(?::[^=\\n]+)?\\s*=\\s*(?:await\\s+)?(?:#{name}\\s*(?:#.*)?$|#{name}\\.(?:#{attribute_pattern})\\b)")
          @@request_alias_pattern_memo[key] = compiled
        end
      end
      source.matches?(pattern)
    end

    private def request_param_key_is_name(node : LibTreeSitter::TSNode, source : String) : Bool
      if Noir::TreeSitter.node_type(node) == "keyword_argument"
        key = Noir::TreeSitter.field(node, "name") || return false
        return false unless Noir::TreeSitter.node_text(key, source) == "key"
        node = Noir::TreeSitter.field(node, "value") || return false
      end
      Noir::TreeSitter.node_type(node).in?("identifier", "attribute")
    end

    private def request_param_type(receiver : LibTreeSitter::TSNode, source : String, name : String,
                                   dicts : Set(String), request_names : Set(String)?, aliases : Hash(String, String)?,
                                   dictionary : Bool, direct_json_method : String?) : String?
      receiver = Noir::TreeSitter.unwrap_expression(receiver)
      if Noir::TreeSitter.node_type(receiver) == "identifier"
        receiver_name = Noir::TreeSitter.node_text(receiver, source)
        return "json" if dicts.includes?(receiver_name)
        return aliases.try { |known| known[receiver_name]? }
      elsif !dictionary
        if direct_json_method && Noir::TreeSitter.node_type(receiver) == "call"
          function = Noir::TreeSitter.field(receiver, "function") || return
          return unless Noir::TreeSitter.node_type(function) == "attribute"
          object = Noir::TreeSitter.field(function, "object") || return
          attr = Noir::TreeSitter.field(function, "attribute") || return
          object_name = Noir::TreeSitter.node_text(object, source)
          return "json" if (object_name == name || request_names.try(&.includes?(object_name)) == true) && Noir::TreeSitter.node_text(attr, source) == direct_json_method
        end
        return unless Noir::TreeSitter.node_type(receiver) == "attribute"
        object = Noir::TreeSitter.field(receiver, "object") || return
        attr = Noir::TreeSitter.field(receiver, "attribute") || return
        object_name = Noir::TreeSitter.node_text(object, source)
        if object_name == name || request_names.try(&.includes?(object_name)) == true
          return REQUEST_PARAM_ATTRIBUTES[Noir::TreeSitter.node_text(attr, source)]?
        end
      end
      nil
    end

    private def request_param_key(node : LibTreeSitter::TSNode, source : String,
                                  strings : Hash(String, String) = NO_STRINGS) : String?
      if Noir::TreeSitter.node_type(node) == "keyword_argument"
        key = Noir::TreeSitter.field(node, "name") || return
        return unless Noir::TreeSitter.node_text(key, source) == "key"
        node = Noir::TreeSitter.field(node, "value") || return
      end

      case Noir::TreeSitter.node_type(node)
      when "identifier", "attribute"
        strings[Noir::TreeSitter.node_text(node, source)]?
      when "string"
        visited = false
        Noir::TreeSitter.each_named_child(node) do |child|
          visited = true
          return if Noir::TreeSitter.node_type(child) == "interpolation"
        end
        return unless visited
        decode_string(node, source)
      when "concatenated_string"
        parts = [] of String
        Noir::TreeSitter.each_named_arg(node) { |child| parts << (request_param_key(child, source, strings) || return) }
        parts.join unless parts.empty?
      when "parenthesized_expression"
        Noir::TreeSitter.first_named_arg(node).try do |child|
          Noir::TreeSitter.descend { request_param_key(child, source, strings) }
        end
      end
    end

    # Every `<x>.<attribute>(...)` call whose attribute is in `attributes`
    # — mount calls such as `app.include_router(router, prefix="/v1")`.
    # Comments and docstrings are not calls, so they never match.
    def extract_attribute_calls(source : String, attributes : Array(String)) : Array(AttributeCall)
      names = attributes.to_set
      return [] of AttributeCall unless names.any? { |attribute| source.includes?(attribute) }

      tag = names.to_a.sort.join(",")
      cache_key = ExtractionResultCache.key(source, "attribute_calls", tag)
      ExtractionResultCache.fetch(@@attribute_call_memo, cache_key, @@memo_mutex) do
        calls = [] of AttributeCall
        Noir::TreeSitter.parse_python(source) do |root|
          Noir::TreeSitter.walk(root) do |node|
            next unless Noir::TreeSitter.node_type(node) == "call"
            function = Noir::TreeSitter.field(node, "function")
            next unless function && Noir::TreeSitter.node_type(function) == "attribute"
            attribute = Noir::TreeSitter.field(function, "attribute")
            next unless attribute
            name = Noir::TreeSitter.node_text(attribute, source)
            next unless names.includes?(name)
            next unless arguments = Noir::TreeSitter.field(node, "arguments")

            args = [] of String
            keywords = {} of String => String
            literals = Set(String).new
            Noir::TreeSitter.each_named_child(arguments) do |arg|
              if Noir::TreeSitter.node_type(arg) == "keyword_argument"
                key_node = Noir::TreeSitter.field(arg, "name")
                value = Noir::TreeSitter.field(arg, "value")
                next unless key_node && value
                key_name = Noir::TreeSitter.node_text(key_node, source)
                keywords[key_name] = argument_text(value, source)
                literals << key_name if Noir::TreeSitter.node_type(value) == "string"
              elsif Noir::TreeSitter.node_type(arg) != "comment"
                literals << "##{args.size}" if Noir::TreeSitter.node_type(arg) == "string"
                args << argument_text(arg, source)
              end
            end
            receiver = Noir::TreeSitter.field(function, "object").try { |object| Noir::TreeSitter.node_text(object, source) } || ""
            calls << AttributeCall.new(name, args, keywords, literals, receiver)
          end
        end
        calls
      end
    end

    private def argument_text(node : LibTreeSitter::TSNode, source : String) : String
      Noir::TreeSitter.node_type(node) == "string" ? decode_string(node, source) : Noir::TreeSitter.node_text(node, source)
    end

    # A plain name bound by `name = <value>` / `name: T = <value>` or by a
    # parameter. `scope_row` is the 0-based row of the function whose local it
    # is, -1 at module level. `callee` is the last segment of the called name
    # when the value is a call (`fastmcp.FastMCP(...)` -> "FastMCP"), else empty.
    record NameBinding, name : String, callee : String, scope_row : Int32

    # Every plain-name binding in `source`. Comments and docstrings bind nothing.
    def extract_name_bindings(source : String) : Array(NameBinding)
      bindings = [] of NameBinding
      Noir::TreeSitter.parse_python(source) do |root|
        Noir::TreeSitter.walk(root) do |node|
          case Noir::TreeSitter.node_type(node)
          when "assignment"
            left = Noir::TreeSitter.field(node, "left")
            next unless left && Noir::TreeSitter.node_type(left) == "identifier"
            callee = ""
            right = Noir::TreeSitter.field(node, "right")
            if right && Noir::TreeSitter.node_type(right) == "call" && (function = Noir::TreeSitter.field(right, "function"))
              callee = Noir::TreeSitter.node_text(function, source).split(".").last
            end
            bindings << NameBinding.new(Noir::TreeSitter.node_text(left, source), callee, enclosing_function_rows(node).first? || -1)
          when "parameters"
            row = enclosing_function_rows(node).first? || -1
            Noir::TreeSitter.each_named_child(node) do |param|
              name_node = Noir::TreeSitter.node_type(param) == "identifier" ? param : (Noir::TreeSitter.field(param, "name") || Noir::TreeSitter.first_named_child(param))
              next unless name_node && Noir::TreeSitter.node_type(name_node) == "identifier"
              bindings << NameBinding.new(Noir::TreeSitter.node_text(name_node, source), "", row)
            end
          end
        end
      end
      bindings
    end

    def enclosing_function_rows(node : LibTreeSitter::TSNode) : Array(Int32)
      rows = [] of Int32
      current = Noir::TreeSitter.parent(node)
      while current
        rows << Noir::TreeSitter.node_start_row(current) if Noir::TreeSitter.node_type(current) == "function_definition"
        current = Noir::TreeSitter.parent(current)
      end
      rows
    end

    # A value a loop target binds: its source text (a plain string literal
    # normalized to `"..."`, anything compound parenthesized), the string
    # when it is one, and the items of a tuple, list or dict pair.
    record LoopValue, text : String, string : String?, parts : Array(LoopValue)?

    LOOP_ITERATION_LIMIT = 512
    LOOP_EXITS           = %w[continue_statement break_statement return_statement raise_statement]
    LOOP_SCOPES          = %w[lambda list_comprehension set_comprehension dictionary_comprehension generator_expression named_expression]
    LOOP_ATOMS           = %w[string concatenated_string identifier attribute call subscript list tuple set dictionary integer float true false none parenthesized_expression]

    # Each call statement that sits directly in the body of `for` loops over
    # literal tables, keyed by its 0-based row and byte column (so calls
    # sharing a row keep their own iterations), as one call text per
    # iteration with the loop targets replaced by the element source
    # (`app.add(p, h)` over `[("/a", ha)]` -> `app.add("/a", ha)`). A table
    # is an inline list, tuple or set, a dict's `.items()`, or a name bound
    # once to one and used nowhere else but loops; `imported` returns the
    # literal for a name the file only imports. A loop that can skip the
    # call or rebinds a name it uses is not read; an outer loop that cannot
    # be read drops every iteration when the call reads its targets.
    def loop_bound_calls(source : String, &imported : String -> String?) : Hash(Tuple(Int32, Int32), Array(String))
      calls = {} of Tuple(Int32, Int32) => Array(String)
      return calls unless source.includes?("for ")
      TreeSitter.parse_python(source) do |root|
        TreeSitter.walk(root) do |node|
          next unless TreeSitter.node_type(node) == "expression_statement"
          next unless (call = TreeSitter.first_named_child(node)) && TreeSitter.node_type(call) == "call"
          texts = loop_iterations(root, node, call, source, imported)
          point = LibTreeSitter.ts_node_start_point(call)
          calls[{point.row.to_i, point.column.to_i}] = texts unless texts.empty?
        end
      end
      calls
    end

    def loop_bound_calls(source : String) : Hash(Tuple(Int32, Int32), Array(String))
      loop_bound_calls(source) { |_| nil.as(String?) }
    end

    # The literal the module-level `name` in `source` is bound to, when that
    # one assignment is its only binding and nothing but loops reads it.
    def module_table_literal(source : String, name : String) : String?
      return unless source.includes?(name)
      text = nil.as(String?)
      TreeSitter.parse_python(source) do |root|
        text = table_literal(root, name, source, nil) { |_| nil.as(String?) }
      end
      text
    end

    private def loop_iterations(root, statement, call, source, imported) : Array(String)
      none = [] of String
      args = TreeSitter.field(call, "arguments") || return none
      function = TreeSitter.field(call, "function") || return none
      chain = [] of Tuple(LibTreeSitter::TSNode, LibTreeSitter::TSNode, LibTreeSitter::TSNode)
      child = statement
      while (block = TreeSitter.parent(child)) && TreeSitter.node_type(block) == "block" &&
            (loop_node = TreeSitter.parent(block)) && TreeSitter.node_type(loop_node) == "for_statement"
        chain << {loop_node, block, child}
        child = loop_node
      end
      return none if chain.empty?
      # The loop targets the call reads: rebinding one of them in a body
      # would make the substituted text wrong.
      targets = chain.flat_map { |entry| TreeSitter.field(entry[0], "left").try { |t| loop_target_names(t, source) } || [] of String }
      used = Set(String).new
      TreeSitter.walk(args) { |n| used << TreeSitter.node_text(n, source) if TreeSitter.node_type(n) == "identifier" && targets.includes?(TreeSitter.node_text(n, source)) }
      return none if used.empty?
      envs = [{} of String => LoopValue]
      chain.each do |entry|
        level = loop_level(root, entry[0], entry[1], entry[2], used, source, imported) || return none
        envs = level.flat_map { |outer| envs.map { |inner| outer.merge(inner) } }
        return none if envs.size > LOOP_ITERATION_LIMIT
      end
      head = TreeSitter.node_text(function, source)
      envs.map { |env| "#{head}#{substitute_args(args, env, source) || return none}".gsub(/\s*\n\s*/, " ") }.uniq!
    end

    # One environment per iteration of `loop_node` that reaches `child`, nil
    # when its targets, its table or the statements around `child` in its
    # body are not read. An exit before `child` can skip any row; one after
    # it ends the loop, so only the first row is certain. A loop whose
    # targets the call does not read binds nothing.
    private def loop_level(root, loop_node, block, child, used, source, imported) : Array(Hash(String, LoopValue))?
      target = TreeSitter.field(loop_node, "left") || return
      names = loop_target_names(target, source) || return
      before = true
      bad = false
      stop = false
      TreeSitter.each_named_child(block) do |statement|
        rest = statement
        if same_node?(statement, child)
          before = false
          # An inner loop's `else` runs after it, in this loop's body.
          rest = TreeSitter.field(statement, "alternative") || next
        end
        TreeSitter.walk(rest) do |n|
          exits = LOOP_EXITS.includes?(TreeSitter.node_type(n))
          bad ||= before && exits
          stop ||= exits
          bad ||= loop_bound_names(n, source).any? { |name| used.includes?(name) && (before || !names.includes?(name)) }
        end
      end
      return if bad
      return [{} of String => LoopValue] unless names.any? { |name| used.includes?(name) }
      values = loop_table(root, loop_node, source, imported) || return
      values = values.first(1) if stop
      single = TreeSitter.node_type(target) == "identifier"
      values.map do |value|
        next {names[0] => value} if single
        parts = value.parts
        return unless parts && parts.size == names.size
        names.zip(parts).to_h
      end
    end

    private def loop_target_names(target, source) : Array(String)?
      case TreeSitter.node_type(target)
      when "identifier"
        [TreeSitter.node_text(target, source)]
      when "pattern_list", "tuple_pattern", "list_pattern"
        names = [] of String
        TreeSitter.each_named_child(target) do |n|
          return unless TreeSitter.node_type(n) == "identifier"
          names << TreeSitter.node_text(n, source)
        end
        names unless names.empty? || names.uniq.size != names.size
      end
    end

    # Names `node` itself binds (assignment and loop targets, walrus, `as`,
    # `global`, imports, `del`, nested definitions).
    private def loop_bound_names(node, source) : Array(String)
      binder = case TreeSitter.node_type(node)
               when "assignment", "augmented_assignment", "for_statement", "for_in_clause" then TreeSitter.field(node, "left")
               when "named_expression", "function_definition", "class_definition"          then TreeSitter.field(node, "name")
               when "as_pattern"                                                           then TreeSitter.field(node, "alias")
               when "global_statement", "nonlocal_statement", "delete_statement", "import_statement", "import_from_statement"
                 node
               end
      names = [] of String
      binder.try { |b| TreeSitter.walk(b) { |n| names << TreeSitter.node_text(n, source) if TreeSitter.node_type(n) == "identifier" } }
      names
    end

    # The elements the loop's iterable yields: a literal list/tuple/set, a
    # dict literal's `.items()` as pairs, or the same through a table name.
    private def loop_table(root, loop_node, source, imported) : Array(LoopValue)?
      iterable = TreeSitter.field(loop_node, "right") || return
      items = false
      if TreeSitter.node_type(iterable) == "call" && (function = TreeSitter.field(iterable, "function")) &&
         TreeSitter.node_type(function) == "attribute" && TreeSitter.field(function, "attribute").try { |a| TreeSitter.node_text(a, source) } == "items" &&
         TreeSitter.field(iterable, "arguments").try { |a| TreeSitter.named_arg_count(a) } == 0
        iterable = TreeSitter.field(function, "object") || return
        items = true
      end
      return table_values(iterable, source, items) unless TreeSitter.node_type(iterable) == "identifier"
      literal = table_literal(root, TreeSitter.node_text(iterable, source), source, loop_node) { |name| imported.call(name) } || return
      values = nil.as(Array(LoopValue)?)
      TreeSitter.parse_python(literal) do |table_root|
        statement = TreeSitter.first_named_child(table_root)
        node = statement.try { |s| TreeSitter.first_named_child(s) }
        values = table_values(node, literal, items) if node && !TreeSitter.node_has_error?(table_root)
      end
      values
    end

    private def table_values(node, source, items) : Array(LoopValue)?
      return unless TreeSitter.node_type(node).in?(items ? %w[dictionary] : %w[list tuple set])
      values = [] of LoopValue
      TreeSitter.each_named_arg(node) do |element|
        if items
          return unless TreeSitter.node_type(element) == "pair" && (key = TreeSitter.field(element, "key")) && (value = TreeSitter.field(element, "value"))
          values << LoopValue.new(TreeSitter.node_text(element, source), nil, [loop_value(key, source) || return, loop_value(value, source) || return])
        else
          values << (loop_value(element, source) || return)
        end
      end
      values
    end

    private def loop_value(node, source) : LoopValue?
      return if TreeSitter.node_type(node).ends_with?("splat")
      comment = false
      TreeSitter.walk(node) { |n| comment ||= TreeSitter.node_type(n) == "comment" }
      return if comment
      inner = TreeSitter.unwrap_expression(node)
      parts = nil.as(Array(LoopValue)?)
      if TreeSitter.node_type(inner).in?("tuple", "list")
        list = [] of LoopValue
        TreeSitter.each_named_arg(inner) { |e| list << (loop_value(e, source) || return) }
        parts = list
      end
      string = string_literal(inner, source)
      text = TreeSitter.node_text(node, source).gsub(/\s*\n\s*/, " ")
      if string && !string.matches?(/["\\\n]/)
        text = %("#{string}")
      elsif !LOOP_ATOMS.includes?(TreeSitter.node_type(node))
        text = "(#{text})"
      end
      LoopValue.new(text, string, parts)
    end

    # The literal `name` is bound to: its one assignment in this file, at
    # module level or earlier in the loop's own function, else what
    # `imported` returns for a name the file only imports. Nil when the
    # name is used anywhere but that binding, imports and loop headers.
    private def table_literal(root, name, source, loop_node, &imported : String -> String?) : String?
      assignments = [] of LibTreeSitter::TSNode
      imports = 0
      bad = false
      TreeSitter.walk(root) do |n|
        next unless TreeSitter.node_type(n) == "identifier" && TreeSitter.node_text(n, source) == name
        parent = TreeSitter.parent(n) || next
        case TreeSitter.node_type(parent)
        when "attribute"        then next if field_node?(parent, "attribute", n)
        when "keyword_argument" then next if field_node?(parent, "name", n)
        when "assignment"
          next assignments << parent if field_node?(parent, "left", n)
        end
        if (holder = TreeSitter.parent(parent)) && (TreeSitter.node_type(parent).starts_with?("import") || TreeSitter.node_type(holder).starts_with?("import"))
          imports += 1
        elsif !loop_header_table?(parent, n)
          bad = true
        end
      end
      return if bad
      if assignments.size == 1 && imports == 0
        assignment = assignments[0]
        statement = TreeSitter.parent(assignment) || return
        holder = TreeSitter.parent(statement) || return
        scope = enclosing_function_rows(assignment).first? || -1
        loop_scope = loop_node ? (enclosing_function_rows(loop_node).first? || -1) : -1
        return unless TreeSitter.node_type(statement) == "expression_statement" && (scope == -1 || scope == loop_scope)
        return if loop_node && scope == loop_scope && TreeSitter.node_start_row(assignment) >= TreeSitter.node_start_row(loop_node)
        return unless TreeSitter.node_type(holder) == "module" || TreeSitter.parent(holder).try { |f| TreeSitter.node_type(f) == "function_definition" }
        TreeSitter.field(assignment, "right").try { |right| TreeSitter.node_text(right, source) }
      elsif assignments.empty? && imports == 1 && loop_node
        imported.call(name)
      end
    end

    # Whether `n` (a child of `parent`) is a `for` loop's table, as itself or
    # as the receiver of its `.items()`.
    private def loop_header_table?(parent, n) : Bool
      node = n
      if TreeSitter.node_type(parent) == "attribute" && field_node?(parent, "object", n)
        call = TreeSitter.parent(parent)
        return false unless call && TreeSitter.node_type(call) == "call"
        node = call
      end
      header = TreeSitter.parent(node)
      !!header && TreeSitter.node_type(header) == "for_statement" && field_node?(header, "right", node)
    end

    # `args` with each bound identifier replaced by its value's text and an
    # f-string field naming a bound string by that string. Keyword and
    # attribute names, and nested scopes (lambdas, comprehensions), stay as
    # written. Nil when an f-string field uses a bound name it cannot fill.
    private def substitute_args(args, env, source) : String?
      edits = [] of Tuple(Int32, Int32, String)
      bad = false
      TreeSitter.walk(args) do |n|
        start, finish = node_span(n)
        next if (last = edits.last?) && start < last[1]
        type = TreeSitter.node_type(n)
        if type == "comment"
          edits << {start, finish, ""}
        elsif LOOP_SCOPES.includes?(type)
          edits << {start, finish, TreeSitter.node_text(n, source)}
        elsif type == "interpolation"
          expression = TreeSitter.first_named_child(n)
          value = expression.try { |e| env[TreeSitter.node_text(e, source)]? if TreeSitter.node_type(e) == "identifier" }
          inside = false
          TreeSitter.walk(n) { |i| inside ||= TreeSitter.node_type(i) == "identifier" && env.has_key?(TreeSitter.node_text(i, source)) }
          string = value.try(&.string)
          if string && TreeSitter.named_arg_count(n) == 1 && !string.matches?(/[{}'"\\\n]/)
            edits << {start, finish, string}
          elsif inside
            bad = true
          else
            edits << {start, finish, TreeSitter.node_text(n, source)}
          end
        elsif type == "identifier" && (value = env[TreeSitter.node_text(n, source)]?)
          parent = TreeSitter.parent(n)
          next if parent && (field_node?(parent, "name", n) || field_node?(parent, "attribute", n))
          edits << {start, finish, value.text}
        end
      end
      return if bad
      base, stop = node_span(args)
      String.build do |io|
        position = base
        edits.each do |start, finish, text|
          io << source.byte_slice(position, start - position) << text
          position = finish
        end
        io << source.byte_slice(position, stop - position)
      end
    end

    private def node_span(node) : Tuple(Int32, Int32)
      {LibTreeSitter.ts_node_start_byte(node).to_i, LibTreeSitter.ts_node_end_byte(node).to_i}
    end

    private def same_node?(a, b) : Bool
      node_span(a) == node_span(b) && TreeSitter.node_type(a) == TreeSitter.node_type(b)
    end

    private def field_node?(parent, name, node) : Bool
      TreeSitter.field(parent, name).try { |f| same_node?(f, node) } || false
    end

    # The string constants `source` binds at module level, by name.
    def module_string_constants(source : String) : Hash(String, String)
      key = ExtractionResultCache.key(source, "module_string_constants")
      if cached = @@memo_mutex.synchronize { @@module_string_memo[key]? }
        return cached.dup
      end
      strings = NO_STRINGS
      Noir::TreeSitter.parse_python(source) { |root| strings = cached_module_strings(root, source) }
      strings.dup
    end

    # The `url_prefix=` of the call statement `call_source`, evaluated with
    # the names in `strings`; nil when the call has none or it cannot be read.
    def call_url_prefix(call_source : String, strings : Hash(String, String)) : String?
      prefix = nil
      Noir::TreeSitter.parse_python(call_source) do |root|
        Noir::TreeSitter.walk(root) do |node|
          prefix ||= extract_url_prefix(node, call_source, strings) if Noir::TreeSitter.node_type(node) == "call"
        end
      end
      prefix
    end

    # Walk the `call` node's arguments and return the string value of
    # the `url_prefix` keyword; nil when it is absent or not a string
    # expression `static_string` reads.
    private def extract_url_prefix(call_node : LibTreeSitter::TSNode, source : String, strings : Hash(String, String)) : String?
      args = Noir::TreeSitter.field(call_node, "arguments")
      return unless args
      Noir::TreeSitter.each_named_child(args) do |arg|
        next unless Noir::TreeSitter.node_type(arg) == "keyword_argument"
        key = Noir::TreeSitter.field(arg, "name")
        val = Noir::TreeSitter.field(arg, "value")
        next unless key && val
        next unless Noir::TreeSitter.node_text(key, source) == "url_prefix"
        return static_string(val, source, strings)
      end
      nil
    end

    NO_STRINGS                    = {} of String => String
    NO_STRING_LISTS               = {} of String => Array(String)
    MODULE_STRING_LIST_ASSIGNMENT = /(?m)^[A-Za-z_]\w*(?:\s*:[^=\n]+)?\s*=\s*(?:\(\s*)?[\[\{\(]/

    # Module-level `NAME = <string expression>` bindings, read top down so a
    # constant can build on an earlier one (`USERS = API + "/users"`). A name
    # bound twice is left out: which value is live is not known.
    def module_strings(root : LibTreeSitter::TSNode, source : String) : Hash(String, String)
      return NO_STRINGS unless source.includes?('=')
      strings = {} of String => String
      seen = Set(String).new
      Noir::TreeSitter.each_named_child(root) do |statement|
        next unless Noir::TreeSitter.node_type(statement) == "expression_statement"
        assignment = Noir::TreeSitter.first_named_child(statement)
        next unless assignment && Noir::TreeSitter.node_type(assignment) == "assignment"
        left = Noir::TreeSitter.field(assignment, "left")
        right = Noir::TreeSitter.field(assignment, "right")
        next unless left && right && Noir::TreeSitter.node_type(left) == "identifier"
        name = Noir::TreeSitter.node_text(left, source)
        unless seen.add?(name)
          strings.delete(name)
          next
        end
        if value = static_string(right, source, strings)
          strings[name] = value
        end
      end
      strings
    end

    private def module_string_lists(root : LibTreeSitter::TSNode, source : String,
                                    strings : Hash(String, String)) : Hash(String, Array(String))
      return NO_STRING_LISTS unless source.matches?(MODULE_STRING_LIST_ASSIGNMENT)

      lists = {} of String => Array(String)
      seen = Set(String).new
      Noir::TreeSitter.each_named_child(root) do |statement|
        next unless Noir::TreeSitter.node_type(statement) == "expression_statement"
        assignment = Noir::TreeSitter.first_named_child(statement)
        next unless assignment && Noir::TreeSitter.node_type(assignment) == "assignment"
        left = Noir::TreeSitter.field(assignment, "left")
        right = Noir::TreeSitter.field(assignment, "right")
        next unless left && right && Noir::TreeSitter.node_type(left) == "identifier"
        name = Noir::TreeSitter.node_text(left, source)
        unless seen.add?(name)
          lists.delete(name)
          next
        end
        if value = static_string_list(right, source, strings, lists)
          lists[name] = value
        end
      end
      lists
    end

    private def cached_module_strings(root : LibTreeSitter::TSNode, source : String) : Hash(String, String)
      key = ExtractionResultCache.key(source, "module_string_constants")
      if cached = @@memo_mutex.synchronize { @@module_string_memo[key]? }
        return cached
      end

      strings = module_strings(root, source)
      return strings if strings.empty?

      @@memo_mutex.synchronize { ExtractionResultCache.store_capped(@@module_string_memo, key, strings) }
    end

    private def static_string_list(node : LibTreeSitter::TSNode, source : String,
                                   strings : Hash(String, String),
                                   string_lists : Hash(String, Array(String)) = NO_STRING_LISTS) : Array(String)?
      case Noir::TreeSitter.node_type(node)
      when "list", "tuple", "set"
        values = [] of String
        Noir::TreeSitter.each_named_arg(node) do |item|
          values << (static_string(item, source, strings) || return)
        end
        values
      when "identifier", "attribute"
        string_lists[Noir::TreeSitter.node_text(node, source)]?
      when "parenthesized_expression"
        Noir::TreeSitter.first_named_child(node).try { |inner| static_string_list(inner, source, strings, string_lists) }
      when "binary_operator"
        operator = Noir::TreeSitter.field(node, "operator")
        left = Noir::TreeSitter.field(node, "left")
        right = Noir::TreeSitter.field(node, "right")
        return unless operator && left && right && Noir::TreeSitter.node_text(operator, source) == "+"
        head = static_string_list(left, source, strings, string_lists) || return
        tail = static_string_list(right, source, strings, string_lists) || return
        head + tail
      end
    end

    # Read quoted Python strings without treating f-strings or bytes as names.
    def string_literal(node : LibTreeSitter::TSNode, source : String) : String?
      kind = Noir::TreeSitter.python_node_type(node)
      if kind == "parenthesized_expression"
        node = Noir::TreeSitter.unwrap_expression(node)
        kind = Noir::TreeSitter.python_node_type(node)
      end
      case kind
      when "string"
        start = Noir::TreeSitter.first_named_child(node) || return
        # Most keys have no prefix and just one content node. Check the
        # opener directly and avoid a regex split and a string builder.
        first = source.to_slice[LibTreeSitter.ts_node_start_byte(start).to_i]?
        opener = first == '"'.ord || first == '\''.ord ? "" : Noir::TreeSitter.node_text(start, source)
        return if opener.includes?('f') || opener.includes?('F') || opener.includes?('b') || opener.includes?('B')
        if LibTreeSitter.ts_node_named_child_count(node) == 3
          content = LibTreeSitter.ts_node_named_child(node, 1_u32)
          if Noir::TreeSitter.python_node_type(content) == "string_content"
            return decode_text_content(Noir::TreeSitter.node_text(content, source), opener)
          end
        end
        decode_string(node, source)
      when "concatenated_string"
        parts = [] of String
        Noir::TreeSitter.each_named_arg(node) { |part| parts << (string_literal(part, source) || return) }
        parts.join
      end
    end

    # The value of a string expression: a literal, an f-string, a name (plain
    # or dotted) in `strings`, or those joined by `+` or adjacency. Nil when
    # a part is not one of these.
    private def static_string(node : LibTreeSitter::TSNode, source : String, strings : Hash(String, String)) : String?
      case Noir::TreeSitter.node_type(node)
      when "string"
        decode_string(node, source, strings)
      when "identifier", "attribute"
        strings[Noir::TreeSitter.node_text(node, source)]?
      when "parenthesized_expression"
        Noir::TreeSitter.first_named_arg(node).try { |inner| static_string(inner, source, strings) }
      when "concatenated_string"
        parts = [] of String
        Noir::TreeSitter.each_named_arg(node) do |part|
          parts << (static_string(part, source, strings) || return)
        end
        parts.join
      when "binary_operator"
        operator = Noir::TreeSitter.field(node, "operator")
        left = Noir::TreeSitter.field(node, "left")
        right = Noir::TreeSitter.field(node, "right")
        return unless operator && left && right && Noir::TreeSitter.node_text(operator, source) == "+"
        head = static_string(left, source, strings) || return
        tail = static_string(right, source, strings) || return
        head + tail
      end
    end

    # ---- private helpers --------------------------------------------------

    private def collect_decorations(deco_def : LibTreeSitter::TSNode,
                                    source : String,
                                    router_names : Array(String)?,
                                    extra_attributes : Hash(String, String)?,
                                    sink : Array(Decoration),
                                    bare_route : Bool = false,
                                    pathless : Bool = false,
                                    bare_routers : Array(String)? = nil,
                                    rule_wrappers : Bool = false,
                                    strings : Hash(String, String) = NO_STRINGS,
                                    string_lists : Hash(String, Array(String)) = NO_STRING_LISTS)
      # A decorated_definition has one or more `decorator` named children
      # followed by a `function_definition` / `class_definition` in the
      # `definition` field.
      def_node = Noir::TreeSitter.field(deco_def, "definition")
      def_line = def_node ? Noir::TreeSitter.node_start_row(def_node) : -1
      def_name = ""
      if def_node && (name_node = Noir::TreeSitter.field(def_node, "name"))
        def_name = Noir::TreeSitter.node_text(name_node, source)
      end
      scope_rows = enclosing_function_rows(deco_def)

      Noir::TreeSitter.each_named_child(deco_def) do |child|
        next unless Noir::TreeSitter.node_type(child) == "decorator"
        call = find_call_inside_decorator(child)
        unless call
          # Uncalled `@rt`: a GET route at an empty path.
          Noir::TreeSitter.each_named_child(child) do |ident|
            next unless bare_routers && Noir::TreeSitter.node_type(ident) == "identifier"
            name = Noir::TreeSitter.node_text(ident, source)
            next unless bare_routers.includes?(name)
            sink << Decoration.new(name, "route", "", ["GET"], Noir::TreeSitter.node_start_row(child), def_line, def_name, [""], scope_rows: scope_rows)
          end
          next
        end
        if deco = decode_route_call(call, source, router_names, extra_attributes, bare_route, pathless, bare_routers,
             rule_wrappers, strings, string_lists: string_lists)
          router_name, attribute_name, paths, methods, keywords, rule_wrapper = deco
          sink << Decoration.new(
            router_name,
            attribute_name,
            paths.first,
            methods,
            Noir::TreeSitter.node_start_row(child),
            def_line,
            def_name,
            paths,
            keywords,
            rule_wrapper,
            scope_rows,
          )
        end
      end
    end

    # `"PUT"` / `"get"` — a bare verb token, not a route path. `*` is
    # aiohttp's any-method wildcard.
    private def bare_http_method?(text : String) : Bool
      return true if text == "*"
      HTTP_METHODS.includes?(text.downcase)
    end

    # A `decorator` node wraps either a plain expression (`@foo`) or a
    # call expression (`@foo.route("/x")`). We want the call.
    private def find_call_inside_decorator(decorator : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      Noir::TreeSitter.each_named_child(decorator) do |child|
        case Noir::TreeSitter.node_type(child)
        when "call"
          return child
        end
      end
      nil
    end

    # Given a `call` node that represents `<router>.<method>(...)` or
    # `<router>.route(...)`, returns {router_name, attribute, paths,
    # methods, keywords} or nil. Callers resolving dotted receivers may opt
    # in once they have checked the receiver's binding.
    def decode_route_call(call : LibTreeSitter::TSNode,
                          source : String,
                          router_names : Array(String)?,
                          extra_attributes : Hash(String, String)? = nil,
                          bare_route : Bool = false,
                          pathless : Bool = false,
                          bare_routers : Array(String)? = nil,
                          rule_wrappers : Bool = false,
                          strings : Hash(String, String) = NO_STRINGS,
                          dotted_receiver : Bool = false,
                          string_lists : Hash(String, Array(String)) = NO_STRING_LISTS) : Tuple(String, String, Array(String), Array(String), Hash(String, String), String)?
      function = Noir::TreeSitter.field(call, "function")
      return unless function

      ident = Noir::TreeSitter.node_type(function) == "identifier" ? Noir::TreeSitter.node_text(function, source) : nil
      if bare_route && ident == "route"
        router_name = ""
        attr_name = "route"
      elsif ident && bare_routers.try(&.includes?(ident))
        router_name = ident
        attr_name = "route"
      else
        return unless Noir::TreeSitter.node_type(function) == "attribute"

        object = Noir::TreeSitter.field(function, "object")
        attribute = Noir::TreeSitter.field(function, "attribute")
        return unless object && attribute
        return unless Noir::TreeSitter.node_type(object) == "identifier" || (dotted_receiver && Noir::TreeSitter.node_type(object) == "attribute")
        return unless Noir::TreeSitter.node_type(attribute) == "identifier"

        router_name = Noir::TreeSitter.node_text(object, source)
        attr_name = Noir::TreeSitter.node_text(attribute, source)

        if router_names && !router_names.includes?(router_name)
          return
        end
      end

      method_from_attr =
        if attr_name == "route"
          nil
        elsif HTTP_METHODS.includes?(attr_name)
          attr_name.upcase
        elsif extra_attributes && extra_attributes.has_key?(attr_name)
          extra_attributes[attr_name]
        else
          return
        end

      args = Noir::TreeSitter.field(call, "arguments")
      return unless args

      path = ""
      list_paths = [] of String
      keywords = {} of String => String
      methods = [] of String
      # Positional strings in order. The path is normally the first one, but
      # aiohttp's `RouteTableDef` spells its generic decorator
      # `@routes.route('PUT', '/profile')` — method first, path second. Taking
      # the first string blindly turned that into the route `/PUT`. Collect
      # them and pick below, so a leading bare verb is read as the method it
      # is instead of as a path.
      positional_strings = [] of String
      positional_methods = [] of String
      wrapped = nil
      Noir::TreeSitter.each_named_arg(args) do |arg|
        arg = Noir::TreeSitter.unwrap_expression(arg)
        case Noir::TreeSitter.node_type(arg)
        when "string"
          positional_strings << decode_string(arg, source, strings)
        when "concatenated_string", "binary_operator"
          # A path spelled as a module constant (`@bp.route(DOWNLOAD_PATH)`)
          # or built from one is the string it evaluates to.
          static_string(arg, source, strings).try { |value| positional_strings << value }
        when "identifier"
          name = Noir::TreeSitter.node_text(arg, source)
          if value = static_string(arg, source, strings)
            positional_strings << value
          elsif values = string_lists[name]?
            if (first = values.first?) && bare_http_method?(first)
              positional_methods = values.map(&.upcase)
            else
              list_paths = values if list_paths.empty?
            end
          end
        when "call"
          # `route(org_scoped_rule("/login"))`: a one-string call as the
          # leading positional argument.
          wrapped ||= wrapped_rule(arg, source) if rule_wrappers && positional_strings.empty?
        when "list", "tuple", "set"
          # `@http.route(["/shop", "/shop/page/<int:page>"])` — one handler,
          # several paths. Only the first list counts.
          if list_paths.empty?
            list_paths = decode_path_list(arg, source, strings)
            # A positional verb list (`route(PATH, ["GET", "POST"])` in
            # Bottle, Sanic and Lambda Powertools) is the methods.
            positional_methods = decode_method_list(arg, source, strings, string_lists) if list_paths.empty?
          end
        when "keyword_argument"
          name = Noir::TreeSitter.field(arg, "name")
          value = Noir::TreeSitter.field(arg, "value")
          next unless name && value
          key = Noir::TreeSitter.node_text(name, source)
          keywords[key] = Noir::TreeSitter.node_type(value) == "string" ? decode_string(value, source) : Noir::TreeSitter.node_text(value, source)
          # Odoo's `route=` keyword takes a path or a list of paths.
          if key == "route" && list_paths.empty? && Noir::TreeSitter.node_type(value).in?("list", "tuple", "set")
            list_paths = decode_path_list(value, source, strings)
          end
          # `methods=` (Flask / Sanic) / `method=` (Bottle).
          # `decode_method_list` handles a list or a bare string.
          if key == "methods" || key == "method"
            methods = decode_method_list(value, source, strings, string_lists)
          elsif (key == "path" || key == "rule" || key == "uri" || key == "route") && path.empty? &&
                (keyword_path = Noir::TreeSitter.node_type(value) == "string" ? decode_string(value, source, strings) : static_string(value, source, strings))
            # `path=`/`rule=`/`uri=` keyword forms — FastAPI's
            # `@app.get(path="/x")`, Bottle's `@app.route(path="/x")`,
            # Sanic / aiohttp variants. Only accept the keyword if no
            # positional path has been seen, so a stray `path=` kwarg
            # later in the call can't overwrite a real positional.
            path = keyword_path
          elsif (key == "path" || key == "rule" || key == "uri" || key == "route") && path.empty? && list_paths.empty?
            list_paths = string_lists[Noir::TreeSitter.node_text(value, source)]? || [] of String
          end
        end
      end

      rule_wrapper = ""
      if wrapped && path.empty? && positional_strings.empty? && list_paths.empty?
        rule_wrapper, wrapped_path = wrapped
        positional_strings << wrapped_path
      end

      leading_verb = nil
      if path.empty? && positional_strings.empty?
        list_paths.reject!(&.empty?)
        path = list_paths.first? || ""
      end
      if path.empty?
        # A leading bare verb is only a verb when something else can be the
        # path; `@app.route("/get")` must stay a path.
        if positional_strings.size > 1 && bare_http_method?(positional_strings[0])
          leading_verb = positional_strings[0].upcase
          path = positional_strings[1]
        else
          path = positional_strings.first? || ""
        end
      end

      # An explicit empty string (`@ns.route("")`, `@bp.get("")`) is the
      # router's own prefix, not a missing path.
      return if path.empty? && !pathless && positional_strings.first? != ""

      # `route(PATH, "POST")` — a bare verb after the path is the method.
      if methods.empty? && positional_methods.empty? && !leading_verb &&
         (verb = positional_strings[1]?) && verb != "*" && bare_http_method?(verb)
        positional_methods = [verb.upcase]
      end
      methods = positional_methods if methods.empty?
      if methods.empty?
        if fallback = leading_verb || method_from_attr
          methods = [fallback]
        else
          methods = ["GET"] # Flask default for generic `.route` without methods=
        end
      end
      paths = list_paths.size > 1 && path == list_paths.first ? list_paths : [path]
      deduplicate_route_values(paths)
      deduplicate_route_values(methods)
      {router_name, attr_name, paths, methods, keywords, rule_wrapper}
    end

    # `{function, path}` for a `name("/path")` / `mod.name("/path")` call
    # whose only argument is a string literal.
    private def wrapped_rule(call : LibTreeSitter::TSNode, source : String) : Tuple(String, String)?
      function = Noir::TreeSitter.field(call, "function") || return
      return unless Noir::TreeSitter.node_type(function).in?("identifier", "attribute")
      args = Noir::TreeSitter.field(call, "arguments") || return
      only = nil
      count = 0
      Noir::TreeSitter.each_named_child(args) do |arg|
        count += 1
        only = arg
      end
      return unless count == 1 && only && Noir::TreeSitter.node_type(only) == "string"
      {Noir::TreeSitter.node_text(function, source), decode_string(only, source)}
    end

    # Decode Python text escapes once, before joining adjacent literals
    # (each part can have its own raw prefix). Unknown escapes retain the
    # backslash. Invalid code points must not abort the rest of the scan.
    TEXT_ESCAPE = /\\(?:x[\da-fA-F]{2}|u[\da-fA-F]{4}|U[\da-fA-F]{8}|[0-7]{1,3}|\r\n|.)/m

    def decode_text_content(text : String, opener : String) : String
      # Python normalizes physical newlines before decoding literals,
      # including raw strings. An explicit \\r escape still denotes CR.
      text = text.gsub(/\r\n?/, "\n") if text.includes?('\r')
      return text unless text.includes?('\\')
      return text if opener.includes?('r') || opener.includes?('R')
      text.gsub(TEXT_ESCAPE) do |seq|
        case seq
        when "\\\n", "\\\r", "\\\r\n" then ""
        when "\\\\"                   then "\\"
        when "\\'"                    then "'"
        when "\\\""                   then "\""
        when "\\n"                    then "\n"
        when "\\r"                    then "\r"
        when "\\t"                    then "\t"
        when "\\b"                    then "\b"
        when "\\f"                    then "\f"
        when "\\v"                    then "\v"
        when "\\a"                    then "\a"
        else
          code = case seq[1]
                 when 'x', 'u', 'U' then seq[2..].to_i64?(16)
                 when '0'..'7'      then seq[1..].to_i64?(8)
                 end
          code && code <= Char::MAX_CODEPOINT && !(0xD800..0xDFFF).includes?(code) ? code.chr.to_s : seq
        end
      end
    end

    private def decode_string(string_node : LibTreeSitter::TSNode, source : String,
                              strings : Hash(String, String) = NO_STRINGS) : String
      # Walk the string's children. A regular Python string has one
      # `string_content` child; an f-string interleaves
      # `string_content` with `interpolation` nodes. Pre-fix, the
      # interpolation children were dropped entirely, so
      # `f"/api/{VERSION}/items"` collapsed to "/api//items" (and
      # then the optimizer normalized the double-slash) — the user's
      # URL silently lost the path segment.
      #
      # Preserve interpolations as `{expr}` placeholders so:
      #   * the path-parameter extractor downstream sees them and
      #     adds the param to `params` (just like a Flask
      #     `<int:id>` or FastAPI `{id}` would)
      #   * the rendered URL keeps a faithful template of the route,
      #     not a misleading partial.
      opener = ""
      buf = String.build do |io|
        Noir::TreeSitter.each_named_child(string_node) do |child|
          case Noir::TreeSitter.node_type(child)
          when "string_start"
            opener = Noir::TreeSitter.node_text(child, source)
          when "string_content"
            io << decode_text_content(Noir::TreeSitter.node_text(child, source), opener)
          when "interpolation"
            # Source text of an interpolation includes the braces
            # (`{VERSION}` / `{user.id}`). A field naming a module
            # string is that string; any other is written back verbatim
            # so the placeholder shape is preserved.
            field = Noir::TreeSitter.node_text(child, source)
            io << (strings[field[1...-1].strip]? || field)
          end
        end
      end
      buf
    end

    # String elements of a list of paths. Bottle and Sanic take a list of
    # verbs positionally (`@app.route(PATH, ["GET", "POST"])`); a list whose
    # first element is a bare verb is that, not paths.
    private def decode_path_list(list : LibTreeSitter::TSNode, source : String,
                                 strings : Hash(String, String) = NO_STRINGS) : Array(String)
      paths = [] of String
      Noir::TreeSitter.each_named_child(list) do |elem|
        value = Noir::TreeSitter.node_type(elem) == "string" ? decode_string(elem, source, strings) : static_string(elem, source, strings)
        value.try { |path| paths << path }
      end
      return [] of String if (first = paths.first?) && bare_http_method?(first)
      paths
    end

    private def decode_method_list(value : LibTreeSitter::TSNode, source : String,
                                   strings : Hash(String, String) = NO_STRINGS,
                                   string_lists : Hash(String, Array(String)) = NO_STRING_LISTS) : Array(String)
      methods = [] of String
      case Noir::TreeSitter.node_type(value)
      when "list", "tuple", "set"
        Noir::TreeSitter.each_named_arg(value) do |item|
          decoded = Noir::TreeSitter.node_type(item) == "string" ? decode_string(item, source, strings) : static_string(item, source, strings)
          if method = decoded
            methods << method.upcase
          end
        end
      when "string", "identifier", "attribute", "concatenated_string", "binary_operator"
        if items = string_lists[Noir::TreeSitter.node_text(value, source)]?
          items.each { |item| methods << item.upcase }
        elsif method = static_string(value, source, strings)
          methods << method.upcase
        end
      end
      methods
    end

    private def deduplicate_route_values(values : Array(String)) : Nil
      index = 0
      while index < values.size
        next_index = index + 1
        while next_index < values.size
          if values[index] == values[next_index]
            values.delete_at(next_index)
          else
            next_index += 1
          end
        end
        index += 1
      end
    end
  end
end
