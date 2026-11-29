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
    HTTP_METHODS = %w[get post put patch delete head options trace query]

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

    # Process-wide memo: same CodeLocator source buffer is often fed to
    # decorations + blueprints (and to multiple framework analyzers).
    @@decoration_memo = Hash(UInt64, Array(Decoration)).new
    @@blueprint_memo = Hash(UInt64, Array(BlueprintDecl)).new
    @@request_param_memo = Hash(UInt64, Array(Tuple(String, String))).new
    @@memo_mutex = Mutex.new

    ExtractionResultCache.register_clearer do
      @@memo_mutex.synchronize do
        @@decoration_memo.clear
        @@blueprint_memo.clear
        @@request_param_memo.clear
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
      strings = module_strings(root, source)
      Noir::TreeSitter.walk(root) do |node|
        next unless Noir::TreeSitter.node_type(node) == "decorated_definition"
        collect_decorations(node, source, router_names, extra_attributes, results, bare_route, pathless, bare_routers, rule_wrappers, strings)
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
      strings = module_strings(root, source)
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
      routers = router_names ? router_names.join(",") : "*"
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
    def extract_request_params(source : String, name : String, *, dictionary : Bool = false) : Array(Tuple(String, String))
      key = ExtractionResultCache.key(source, "request_params:#{dictionary}:#{name}")
      ExtractionResultCache.fetch(@@request_param_memo, key, @@memo_mutex) do
        json = [] of Tuple(String, String)
        attributes = [] of Tuple(String, String)
        dicts = Set(String).new
        dicts << name if dictionary
        Noir::TreeSitter.parse_python(source) do |root|
          unless dictionary
            Noir::TreeSitter.walk(root) do |node|
              next unless Noir::TreeSitter.node_type(node) == "assignment"
              left = Noir::TreeSitter.field(node, "left") || next
              right = Noir::TreeSitter.field(node, "right") || next
              next unless Noir::TreeSitter.node_type(left) == "identifier"
              right = Noir::TreeSitter.first_named_child(right) || next if Noir::TreeSitter.node_type(right) == "await"
              next unless Noir::TreeSitter.node_type(right) == "call"
              function = Noir::TreeSitter.field(right, "function") || next
              next unless Noir::TreeSitter.node_type(function) == "attribute"
              receiver = Noir::TreeSitter.field(function, "object") || next
              method = Noir::TreeSitter.field(function, "attribute") || next
              if Noir::TreeSitter.node_text(receiver, source) == name && Noir::TreeSitter.node_text(method, source) == "json"
                dicts << Noir::TreeSitter.node_text(left, source)
              end
            end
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
              next unless method.in?("get", "getlist")
              receiver = Noir::TreeSitter.field(function, "object")
              args = Noir::TreeSitter.field(node, "arguments") || next
              argument = Noir::TreeSitter.first_named_arg(args)
            else
              next
            end
            next unless receiver && argument
            type = request_param_type(receiver, source, name, dicts, dictionary) || next
            param = request_param_key(argument, source) || next
            next if type == "json" && method == "getlist"
            (type == "json" ? json : attributes) << {param, type}
          end
        end
        json.concat(attributes).uniq!
      end
    end

    private def request_param_type(receiver : LibTreeSitter::TSNode, source : String, name : String,
                                   dicts : Set(String), dictionary : Bool) : String?
      receiver = Noir::TreeSitter.unwrap_expression(receiver)
      if Noir::TreeSitter.node_type(receiver) == "identifier"
        return "json" if dicts.includes?(Noir::TreeSitter.node_text(receiver, source))
      elsif !dictionary && Noir::TreeSitter.node_type(receiver) == "attribute"
        object = Noir::TreeSitter.field(receiver, "object") || return
        attr = Noir::TreeSitter.field(receiver, "attribute") || return
        if Noir::TreeSitter.node_text(object, source) == name
          return REQUEST_PARAM_ATTRIBUTES[Noir::TreeSitter.node_text(attr, source)]?
        end
      end
      nil
    end

    private def request_param_key(node : LibTreeSitter::TSNode, source : String) : String?
      case Noir::TreeSitter.node_type(node)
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
        Noir::TreeSitter.each_named_child(node) { |child| parts << (request_param_key(child, source) || return) }
        parts.join unless parts.empty?
      when "parenthesized_expression"
        Noir::TreeSitter.first_named_child(node).try do |child|
          Noir::TreeSitter.descend { request_param_key(child, source) }
        end
      end
    end

    # A `<receiver>.<attribute>(...)` call: positional arguments (string
    # literals decoded, anything else as source text) and keywords.
    # `literals` names the string arguments: keyword names, and `#<index>`
    # for positional ones. `receiver` is the source text before `.<attribute>`.
    record AttributeCall, attribute : String, args : Array(String), keywords : Hash(String, String),
      literals : Set(String) = Set(String).new, receiver : String = ""

    # Every `<x>.<attribute>(...)` call whose attribute is in `attributes`
    # — mount calls such as `app.include_router(router, prefix="/v1")`.
    # Comments and docstrings are not calls, so they never match.
    def extract_attribute_calls(source : String, attributes : Array(String)) : Array(AttributeCall)
      calls = [] of AttributeCall
      Noir::TreeSitter.parse_python(source) do |root|
        Noir::TreeSitter.walk(root) do |node|
          next unless Noir::TreeSitter.node_type(node) == "call"
          function = Noir::TreeSitter.field(node, "function")
          next unless function && Noir::TreeSitter.node_type(function) == "attribute"
          attribute = Noir::TreeSitter.field(function, "attribute")
          next unless attribute
          name = Noir::TreeSitter.node_text(attribute, source)
          next unless attributes.includes?(name)
          next unless arguments = Noir::TreeSitter.field(node, "arguments")

          args = [] of String
          keywords = {} of String => String
          literals = Set(String).new
          Noir::TreeSitter.each_named_child(arguments) do |arg|
            if Noir::TreeSitter.node_type(arg) == "keyword_argument"
              key = Noir::TreeSitter.field(arg, "name")
              value = Noir::TreeSitter.field(arg, "value")
              next unless key && value
              key_name = Noir::TreeSitter.node_text(key, source)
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

    # Literal values of a for target at each direct call statement in its
    # suite. A nested scope or reassignment must not inherit a stale value.
    def loop_call_strings(source : String) : Hash(Tuple(Int32, String), Array(String))
      bindings = {} of Tuple(Int32, String) => Array(String)
      return bindings unless source.includes?("for ") && source.includes?("add_api_")
      TreeSitter.parse_python(source) do |root|
        TreeSitter.walk(root) do |node|
          next unless TreeSitter.node_type(node) == "for_statement"
          target = TreeSitter.field(node, "left") || next
          values = TreeSitter.field(node, "right") || next
          body = TreeSitter.field(node, "body") || next
          next unless TreeSitter.node_type(target) == "identifier" && TreeSitter.node_type(values).in?("list", "tuple")
          name = TreeSitter.node_text(target, source)
          paths = decode_path_list(values, source)
          TreeSitter.each_named_child(body) do |statement|
            next if TreeSitter.node_type(statement) == "comment"
            break unless TreeSitter.node_type(statement) == "expression_statement"
            call = TreeSitter.first_named_child(statement)
            break unless call && TreeSitter.node_type(call) == "call"
            bindings[{TreeSitter.node_start_row(call), name}] = paths unless paths.empty?
          end
        end
      end
      bindings
    end

    # The string constants `source` binds at module level, by name.
    def module_string_constants(source : String) : Hash(String, String)
      strings = NO_STRINGS
      Noir::TreeSitter.parse_python(source) { |root| strings = module_strings(root, source) }
      strings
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

    NO_STRINGS = {} of String => String

    # Module-level `NAME = <string expression>` bindings, read top down so a
    # constant can build on an earlier one (`USERS = API + "/users"`). A name
    # bound twice is left out: which value is live is not known.
    def module_strings(root : LibTreeSitter::TSNode, source : String) : Hash(String, String)
      strings = {} of String => String
      return strings unless source.includes?('=')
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

    # Read quoted Python strings without treating f-strings or bytes as names.
    def string_literal(node : LibTreeSitter::TSNode, source : String) : String?
      node = Noir::TreeSitter.unwrap_expression(node)
      case Noir::TreeSitter.node_type(node)
      when "string"
        start = Noir::TreeSitter.first_named_child(node) || return
        prefix = Noir::TreeSitter.node_text(start, source).split(/['"]/, 2).first
        decode_string(node, source) unless prefix.matches?(/[fb]/i)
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
        Noir::TreeSitter.first_named_child(node).try { |inner| static_string(inner, source, strings) }
      when "concatenated_string"
        parts = [] of String
        Noir::TreeSitter.each_named_child(node) do |part|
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
                                    strings : Hash(String, String) = NO_STRINGS)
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
        if deco = decode_route_call(call, source, router_names, extra_attributes, bare_route, pathless, bare_routers, rule_wrappers, strings)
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
                          dotted_receiver : Bool = false) : Tuple(String, String, Array(String), Array(String), Hash(String, String), String)?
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
      Noir::TreeSitter.each_named_child(args) do |arg|
        case Noir::TreeSitter.node_type(arg)
        when "string", "identifier", "concatenated_string", "binary_operator"
          # A path spelled as a module constant (`@bp.route(DOWNLOAD_PATH)`)
          # or built from one is the string it evaluates to.
          static_string(arg, source, strings).try { |value| positional_strings << value }
        when "call"
          # `route(org_scoped_rule("/login"))`: a one-string call as the
          # leading positional argument.
          wrapped ||= wrapped_rule(arg, source) if rule_wrappers && positional_strings.empty?
        when "list"
          # `@http.route(["/shop", "/shop/page/<int:page>"])` — one handler,
          # several paths. Only the first list counts.
          if list_paths.empty?
            list_paths = decode_path_list(arg, source, strings)
            # A positional verb list (`route(PATH, ["GET", "POST"])` in
            # Bottle, Sanic and Lambda Powertools) is the methods.
            positional_methods = decode_method_list(arg, source) if list_paths.empty?
          end
        when "keyword_argument"
          name = Noir::TreeSitter.field(arg, "name")
          value = Noir::TreeSitter.field(arg, "value")
          next unless name && value
          key = Noir::TreeSitter.node_text(name, source)
          keywords[key] = Noir::TreeSitter.node_type(value) == "string" ? decode_string(value, source) : Noir::TreeSitter.node_text(value, source)
          # Odoo's `route=` keyword takes a path or a list of paths.
          if key == "route" && list_paths.empty? && Noir::TreeSitter.node_type(value) == "list"
            list_paths = decode_path_list(value, source, strings)
          end
          # `methods=` (Flask / Sanic) / `method=` (Bottle).
          # `decode_method_list` handles a list or a bare string.
          if key == "methods" || key == "method"
            methods = decode_method_list(value, source)
          elsif (key == "path" || key == "rule" || key == "uri" || key == "route") && path.empty? &&
                (keyword_path = static_string(value, source, strings))
            # `path=`/`rule=`/`uri=` keyword forms — FastAPI's
            # `@app.get(path="/x")`, Bottle's `@app.route(path="/x")`,
            # Sanic / aiohttp variants. Only accept the keyword if no
            # positional path has been seen, so a stray `path=` kwarg
            # later in the call can't overwrite a real positional.
            path = keyword_path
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

    # Decodes a `string` node's content. Python strings are parsed as
    #   (string (string_start) (string_content)+ (string_end))
    # We concatenate every `string_content` child — handles implicit
    # concatenation inside one literal (`"foo" "bar"` is a separate story
    # at the argument level, not here).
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
      buf = String.build do |io|
        Noir::TreeSitter.each_named_child(string_node) do |child|
          case Noir::TreeSitter.node_type(child)
          when "string_content"
            io << Noir::TreeSitter.node_text(child, source)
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
        static_string(elem, source, strings).try { |value| paths << value }
      end
      return [] of String if (first = paths.first?) && bare_http_method?(first)
      paths
    end

    private def decode_method_list(value : LibTreeSitter::TSNode, source : String) : Array(String)
      methods = [] of String
      case Noir::TreeSitter.node_type(value)
      when "list", "tuple", "set"
        Noir::TreeSitter.each_named_child(value) do |elem|
          if Noir::TreeSitter.node_type(elem) == "string"
            methods << decode_string(elem, source).upcase
          end
        end
      when "string"
        methods << decode_string(value, source).upcase
      end
      methods
    end
  end
end
