require "../ext/tree_sitter/tree_sitter"
require "./js_object_config_extractor"
require "../utils/url_path"

module Noir
  # Tree-sitter reader for React Router v7's route config (`app/routes.ts`).
  #
  # ```
  # export default [
  #   index("routes/home.tsx"),
  #   route("about", "routes/about.tsx"),
  #   layout("routes/auth/layout.tsx", [
  #     route("login", "routes/auth/login.tsx"),
  #   ]),
  #   ...prefix("concerts", [
  #     route(":city", "routes/concerts/city.tsx"),
  #   ]),
  #   ...(await flatRoutes()),
  # ] satisfies RouteConfig;
  # ```
  #
  # Yields one `Route` per `route()` / `index()` call with the path joined
  # through every enclosing `route()` / `prefix()`, in React Router syntax
  # (`/concerts/:city`). `layout()` adds no path and is not itself a URL.
  # `flatRoutes()` is reported as a flag: the file convention it turns on
  # is the analyzer's business, not the config's.
  #
  # A path or file may also be a constant: a name, an `as const` or enum
  # member, a template or a `+` of those, imported or not.
  module TreeSitterReactRouterConfigExtractor
    extend self

    struct Route
      getter path : String
      # As written: relative to the app directory (`routes/home.tsx`).
      getter file : String
      # 1-based, for `PathInfo`.
      getter line : Int32

      def initialize(@path, @file, @line)
      end
    end

    struct Config
      getter routes : Array(Route)
      getter? flat_routes : Bool
      # Whether the config settles the routes, so that without `flatRoutes()`
      # there is no file convention to fall back on.
      getter? declared : Bool
      # The config was read through, but a path or file in it is not known.
      getter? unresolved : Bool

      def initialize(@routes, @flat_routes, @declared, @unresolved)
      end
    end

    # Importing file and specifier → path and source of the module.
    alias Loader = Proc(String, String, {String, String}?)
    private alias TS = Noir::TreeSitter
    private alias Node = LibTreeSitter::TSNode
    # Path, name and keys → whether the module exports it, and its string.
    private alias Memo = Hash({String, String, Array(String)}, {Bool, String?})

    def extract(source : String, path : String = "", loader : Loader? = nil) : Config
      walker = Walker.new(source, path, loader)
      Noir::TreeSitter.parse_js_family(source, path) { |root| walker.run(root) }
      Config.new(walker.routes, walker.flat_routes?, walker.declared?, walker.unresolved?)
    end

    # A name and the bytes it is visible in. Only a `const`, an enum, a
    # function or an import says what it holds; anything else just hides an
    # outer name.
    private record Declaration, name : String, start : UInt32, from : UInt32, to : UInt32, value : Node?, import : {String, String}?

    # The names of one module and the strings they are certain to hold.
    private module Constants
      SCOPES = Set{"program", "statement_block", "for_statement", "for_in_statement", "switch_body", "catch_clause", "class"}

      @declarations = Hash(String, Array(Declaration)).new { |hash, name| hash[name] = [] of Declaration }
      @mentions = Hash(String, Array(Node)).new { |hash, name| hash[name] = [] of Node }
      @strings = {} of {UInt32, Array(String), Bool} => String?
      @settled = {} of UInt32 => Bool
      @complete = false

      private def index_names(root : Node) : Nil
        collect(root, root, root)
        @complete = !TS.node_has_error?(root)
      end

      # The innermost declaration of the name `use` spells.
      private def visible(use : Node) : Declaration?
        at = LibTreeSitter.ts_node_start_byte(use)
        @declarations[text(use)].select { |found| found.from <= at < found.to }.min_by? { |found| found.to - found.from }
      end

      # Whether every use of the name only reads it, so that it still holds
      # what it was declared with. `kids.push(…)`, `add(kids)` and
      # `O.a = "b"` do not; nor does an alias that is used like that.
      private def settled?(found : Declaration) : Bool
        @settled.fetch(found.start) do
          @settled[found.start] = false # a cycle
          TS.descend do
            @settled[found.start] = @mentions[found.name].all? do |use|
              LibTreeSitter.ts_node_start_byte(use) == found.start || visible(use).try(&.start) != found.start || read_only?(use)
            end
          end || false
        end
      end

      # Climbs from a use to where its value ends up.
      private def read_only?(node : Node) : Bool
        member = false
        while parent = TS.parent(node)
          case TS.node_type(parent)
          when "export_statement", "export_specifier", "type_query"
            return true
          when "template_substitution" # a tag receives the value itself
            return !TS.parent(parent).try { |template| TS.parent(template) }.try { |tagged| TS.node_type(tagged) == "call_expression" }
          when "binary_expression" # not `a ?? b`, which hands the value on
            return true if TS.field(parent, "operator").try { |sign| text(sign).in?("+", "===", "!==") }
          when "member_expression", "subscript_expression"
            return true if TS.field(parent, "index").try(&.id) == node.id
            member = true
          when "arguments"
            return false unless (call = TS.parent(parent)) && TS.field(call, "function").try { |callee| helper?(callee) }
            return true if TS.first_named_arg(parent).try(&.id) == node.id
            parent = call
          when "call_expression"
            return false if member
          when "return_statement"
            while parent && !TS.node_type(parent).matches?(/function|method/)
              parent = TS.parent(parent)
            end
            return false unless parent
            return settled_name?(parent) if TS.node_type(parent) == "function_declaration"
          when "variable_declarator"
            return settled_name?(parent)
          when "parenthesized_expression", "as_expression", "satisfies_expression", "non_null_expression", "type_assertion",
               "await_expression", "spread_element", "array", "object", "pair", "arrow_function"
          else
            return false
          end
          node = parent
        end
        false
      end

      private def settled_name?(declaration : Node) : Bool
        name = TS.field(declaration, "name")
        return false unless name && TS.node_type(name) == "identifier"
        visible(name).try { |found| settled?(found) } || false
      end

      # A route helper by name, unless the file binds that name otherwise.
      private def helper?(callee : Node) : Bool
        return false unless TS.node_type(callee) == "identifier" && Walker::HELPERS.includes?(text(callee))
        return true unless found = visible(callee)
        found.import.in?({"@react-router/dev/routes", text(callee)}, {"@react-router/fs-routes", text(callee)})
      end

      # The string `node` is, or holds under `keys`. Another module may write
      # to an object that is not `as const`.
      private def string(node : Node, keys = [] of String, number : Bool = false, fixed : Bool = false) : String?
        fixed ||= text(node).matches?(/\bas const(?:\s+satisfies [^{}]+)?\z/)
        node = TS.unwrap_expression(node)
        value = TS.descend do # a long `a + b + …` recurses through fields
          case TS.node_type(node)
          when "string", "template_string" then literal(node, substitute: true) if keys.empty?
          when "number"                    then text(node) if number && keys.empty? && text(node).matches?(/\A(?:0|[1-9]\d{0,14})\z/)
          when "binary_expression"
            sides = {"left", "right"}.map { |side| TS.field(node, side).try { |operand| string(operand) } }
            sides.join if keys.empty? && sides.all? && TS.field(node, "operator").try { |sign| text(sign) } == "+"
          when "member_expression", "subscript_expression"
            object = TS.field(node, "object")
            name = TS.field(node, "property").try { |key| text(key) } || TS.field(node, "index").try { |index| string(index) }
            string(object, [name] + keys, number) if object && name
          when "identifier", "shorthand_property_identifier"
            next unless @complete && (found = visible(node)) && (keys.empty? || settled?(found))
            id = {found.start, keys, number}
            @strings.fetch(id) do
              @strings[id] = nil # a cycle reads as unknown
              @strings[id] = (from = found.import) ? import(*from, keys)[1] : found.value.try { |value| string(value, keys, number) }
            end
          when "object"
            entry(node, keys[0]?).try { |held| string(held, keys[1..], number, fixed: true) } if fixed
          when "enum_declaration" # an initializer may name a sibling
            literal(entry(node, keys[0]?)) if keys.size == 1
          end
        end
        value unless value && value.bytesize > 2048 # doubling `a = b + b` chains
      end

      # What an object or enum holds under `name`, if no spread or computed key follows.
      private def entry(object : Node, name : String?) : Node?
        found = nil
        TS.each_named_arg(TS.field(object, "body") || object) do |item|
          label = TS.field(item, "key") || TS.field(item, "name") || item
          found = TS.field(item, "value") || item if key(label) == name
          found = nil if TS.node_type(label).in?("spread_element", "computed_property_name")
        end
        found
      end

      private def key(node : Node) : String
        literal(node) || text(node)
      end

      private def import(specifier : String, name : String, keys : Array(String)) : {Bool, String?}
        path, source = @loader.try(&.call(@path, specifier)) || return {true, nil.as(String?)}
        name, keys = keys[0]? || return({true, nil}), keys[1..] if name == "*"
        id = {path, name, keys}
        @memo.fetch(id) do
          @memo[id] = {false, nil.as(String?)} # an import cycle
          @memo[id] = TS.parse_js_family(source, path) { |root| Walker.new(source, path, @loader, @memo).export(root, name, keys) }
        end
      rescue # a module that fails to parse must not cost the config its routes
        {true, nil}
      end

      # Whether this module exports `name`, and its string. When two `export *`
      # offer it, or one cannot be opened, that stays unknown.
      def export(root : Node, name : String, keys : Array(String)) : {Bool, String?}
        index_names(root)
        stars = [] of String
        TS.each_named_arg(root) do |statement|
          next unless TS.node_type(statement) == "export_statement"
          from = literal(TS.field(statement, "source"))
          if value = TS.field(statement, "value")
            return {true, string(value, keys)} if name == "default"
          elsif declaration = TS.field(statement, "declaration")
            names = [TS.field(declaration, "name")]
            TS.each_named_arg(declaration) { |item| names << TS.field(item, "name") }
            names.compact.each { |id| return {true, string(id, keys)} if text(id).scan(/[\w$]+/).any?(&.[0].==(name)) }
          elsif (clause = TS.first_named_arg(statement)) && TS.node_type(clause) == "export_clause"
            TS.each_named_arg(clause) do |item|
              next unless (local = TS.field(item, "name")) && key(TS.field(item, "alias") || local) == name
              return from ? import(from, key(local), keys) : {true, string(local, keys)}
            end
          elsif clause && from && TS.node_type(clause) == "namespace_export"
            return import(from, "*", keys) if TS.first_named_arg(clause).try { |id| text(id) } == name
          elsif from
            stars << from
          end
        end
        return {false, nil} if name == "default"
        found = stars.map { |star| import(star, name, keys) }.select(&.[0])
        found.size == 1 ? found[0] : {!found.empty?, nil}
      end

      # `scope` is the nearest enclosing scope, `body` the one a `var` joins.
      private def collect(node : Node, scope : Node, body : Node) : Nil
        type, outer = TS.node_type(node), scope
        parameters = TS.field(node, "parameters") || TS.field(node, "parameter")
        if parameters || SCOPES.includes?(type)
          body = node if type == "statement_block" && (TS.field(scope, "parameters") || TS.field(scope, "parameter"))
          scope = node
        end
        bound_names(parameters) { |id| declare(id, scope) } if parameters
        case type
        when "identifier", "shorthand_property_identifier"
          @mentions[text(node)] << node
        when "import_statement"
          from = literal(TS.field(node, "source")) || ""
          TS.walk(node) do |item|
            exported = {"import_clause" => "default", "namespace_import" => "*"}[TS.node_type(item)]?
            exported ||= TS.field(item, "name").try { |name| key(name) } if TS.node_type(item) == "import_specifier"
            local = TS.field(item, "alias") || TS.field(item, "name") || TS.first_named_arg(item)
            declare(local, scope, import: {from, exported}) if exported && local && TS.node_type(local) == "identifier"
          end
        when "variable_declaration", "lexical_declaration"
          fixed = TS.field(node, "kind").try { |kind| text(kind) } == "const"
          TS.each_named_arg(node) do |item|
            next unless name = TS.field(item, "name")
            value = TS.field(item, "value") if fixed && TS.node_type(name) == "identifier"
            bound_names(name) { |id| declare(id, type == "variable_declaration" ? body : scope, value) }
          end
        when "function_declaration", "generator_function_declaration", "class_declaration", "enum_declaration", "function_expression", "class"
          TS.field(node, "name").try { |id| declare(id, type.ends_with?("_declaration") ? outer : scope, node) }
        when "for_in_statement"
          if (left = TS.field(node, "left")) && (kind = TS.field(node, "kind"))
            bound_names(left) { |id| declare(id, text(kind) == "var" ? body : scope) }
          end
        end
        TS.each_named_child(node) { |child| collect(child, scope, body) }
      end

      # A name declared twice in one scope holds nothing certain.
      private def declare(name : Node, scope : Node, value : Node? = nil, import from : {String, String}? = nil) : Nil
        found = Declaration.new(text(name), LibTreeSitter.ts_node_start_byte(name), LibTreeSitter.ts_node_start_byte(scope), LibTreeSitter.ts_node_end_byte(scope), value, from)
        all = @declarations[text(name)]
        twice = all.index { |other| other.from == found.from && other.to == found.to }
        twice ? (all[twice] = found.copy_with(value: nil, import: nil)) : (all << found)
      end

      # The names a parameter list or pattern binds, or reads for a default.
      private def bound_names(node : Node, &block : Node ->) : Nil
        TS.walk(node) { |name| block.call(name) if TS.node_type(name).in?("identifier", "shorthand_property_identifier_pattern") }
      end
    end

    # Walks what the module default-exports, so an unused array or a
    # commented-out `flatRoutes()` contributes nothing. Identifiers resolve
    # to same-file `const x = ...` bindings, which is how a config is split
    # into named arrays (`...prefix("api", apiRoutes)`).
    #
    # `trace` then reads the export once more, constants included, through the
    # few forms whose result is certain. If it gets to the end, its routes
    # stand; if not, they only add to those of `walk`.
    private class Walker
      include Constants

      HELPERS = Set{"route", "index", "layout", "prefix", "flatRoutes"}

      # Where a traced call stands. `inline`: no constant on the way down.
      private record Place, path : String, absorb : Bool = false, inline : Bool = true

      getter routes = [] of Route
      getter? flat_routes = false
      getter? declared = false
      getter? unresolved = false

      @bindings = {} of String => LibTreeSitter::TSNode
      @resolving = Set(String).new

      @prefixed = Set(UInt32).new
      @withheld = false  # routes of such an array were left out
      @ambiguous = false # `walk` followed a name declared more than once
      @traced = [] of {Route, Bool}
      @traced_flat = false
      @unread = false   # a path or file is not known
      @constant = false # a path or file is not an inline string
      @opaque = false   # part of the export cannot be followed
      @active = Set(UInt32).new

      def initialize(@source : String, @path : String, @loader : Loader?, @memo : Memo = Memo.new)
      end

      def run(root : LibTreeSitter::TSNode) : Nil
        index_names(root)
        exported = nil
        Noir::TreeSitter.walk(root) do |node|
          case Noir::TreeSitter.node_type(node)
          when "variable_declarator"
            name = Noir::TreeSitter.field(node, "name")
            value = Noir::TreeSitter.field(node, "value")
            @bindings[text(name)] = value if name && value && Noir::TreeSitter.node_type(name) == "identifier"
          when "export_statement"
            exported ||= Noir::TreeSitter.field(node, "value")
          end
        end
        # No `export default` (CommonJS, a parse error): read the whole file.
        target = exported # a block-captured var does not narrow
        walk(target, "/") if target
        # No `export default` we could follow (CommonJS, a parse error, an
        # export built some other way): read every helper call in the file.
        # An array under a constant prefix is not one of them: it would be
        # read where it is declared, without the prefix.
        if @routes.empty? && !@flat_routes
          mark_prefixed(root) if @complete
          walk(root, "/")
        end
        @unresolved = @withheld
        @declared = !@routes.empty? || @withheld
        merge_constants(target) if target && @complete
      end

      # The arrays used only as the children of a helper with a constant path.
      private def mark_prefixed(root : Node) : Nil
        uses = Hash(UInt32, Int32).new(0)
        TS.walk(root) do |call|
          next unless TS.node_type(call) == "call_expression" && (helper = callee_name(call)).in?("route", "prefix")
          next unless arguments = TS.field(call, "arguments")
          args = [] of Node
          TS.each_named_arg(arguments) { |arg| args << TS.unwrap_expression(arg) }
          next if args.size < 2 || literal(args[0]) || (path = string(args[0])).nil? || path.strip('/').empty?
          names = [args.last]
          if TS.node_type(args.last) == "array"
            TS.each_named_arg(args.last) { |item| TS.first_named_arg(item).try { |inner| names << inner } if TS.node_type(item) == "spread_element" }
          end
          names.each do |name|
            next unless TS.node_type(name) == "identifier" && (found = visible(name)) && (value = found.value)
            # An absolute child of a `route` stands as written.
            uses[found.start] += 1 unless helper == "route" && absolute_child?(value)
          end
        end
        uses.each do |start, count|
          name = @declarations.each_value.flat_map(&.each).find!(&.start.==(start)).name
          all = @mentions[name].count { |use| visible(use).try(&.start) == start && LibTreeSitter.ts_node_start_byte(use) != start }
          @prefixed << start if all == count
        end
      end

      private def absolute_child?(value : Node) : Bool
        found = false
        TS.walk(value) { |node| found ||= TS.node_type(node).in?("string", "template_string") && literal(node).try(&.starts_with?('/')) || false }
        found
      end

      private def merge_constants(target : Node) : Nil
        trace(target, Place.new("/"))
        return unless @constant || @ambiguous
        if @opaque
          added = @traced.compact_map { |route, inline| route unless inline }
          @routes.concat(added.uniq - @routes)
        else
          @routes = @traced.map(&.[0])
          # Under a path that is not known they may still be the app's own.
          @flat_routes = @traced_flat || (@flat_routes && @unread)
          @declared ||= !@routes.empty?
        end
        @unresolved &&= !@opaque || @withheld
      end

      # Follows the forms that hand on their routes unchanged. Any other call,
      # `kids.map(…)`, a condition or a changed array may drop, move or prefix
      # them, so nothing in there is read.
      private def trace(node : Node, at : Place) : Nil
        node = TS.unwrap_expression(node)
        case TS.node_type(node)
        when "array"
          TS.each_named_arg(node) { |item| trace(item, at) }
        when "spread_element", "await_expression"
          TS.first_named_arg(node).try { |inner| trace(inner, at) }
        when "identifier"
          trace_held(node, at)
        when "call_expression"
          return @opaque = true unless callee = TS.field(node, "function")
          helper?(callee) ? trace_helper(node, at) : trace_held(callee, at, call: true)
        else
          @opaque = true
        end
      end

      private def trace_held(name : Node, at : Place, call : Bool = false) : Nil
        found = visible(name) if TS.node_type(name) == "identifier"
        value = found.value if found && settled?(found)
        value = returned(TS.unwrap_expression(value)) if value && call
        return @opaque = true unless found && value && @active.size < 64 && @active.add?(found.start)
        trace(value, at)
        @active.delete(found.start)
      end

      # What a function returns, if it does nothing but name constants first.
      private def returned(function : Node) : Node?
        return unless TS.node_type(function).in?("arrow_function", "function_expression", "function_declaration")
        return unless body = TS.field(function, "body")
        return body unless TS.node_type(body) == "statement_block"
        steps = [] of Node
        TS.each_named_arg(body) { |step| steps << step }
        return unless (last = steps.pop?) && TS.node_type(last) == "return_statement"
        TS.first_named_arg(last) if steps.all? { |step| TS.node_type(step) == "lexical_declaration" }
      end

      private def trace_helper(call : Node, at : Place) : Nil
        args = [] of Node
        TS.field(call, "arguments").try { |list| TS.each_named_arg(list) { |arg| args << TS.unwrap_expression(arg) } }
        return @opaque = true if args.any? { |arg| TS.node_type(arg) == "spread_element" }
        name, line, own = callee_name(call), TS.node_start_row(call) + 1, 1
        case name
        when "flatRoutes"
          # Under a constant prefix they are not the convention's own URLs.
          return at.inline || at.path == "/" ? (@traced_flat = true) : (@unresolved = true)
        when "index"
          file = constant(args[0]?)
          @traced << {Route.new(at.path, file, line), at.inline && !literal(args[0]).nil?} if file
          return
        when "route"
          own = 2
          # `route(null, …)` adds no path, like a layout.
          unless args[0]?.try { |arg| TS.node_type(arg).in?("null", "undefined") }
            path, file = constant(args[0]?), constant(args[1]?)
            return unless path
            inline = at.inline && args.first(2).all? { |arg| literal(arg) }
            whole = path.starts_with?('/') && !at.absorb # as in `emit`
            at = Place.new(whole ? path : Noir::URLPath.join_absorbing(at.path, path), inline: inline)
            @traced << {Route.new(at.path, file, line), inline} if file
          end
        when "prefix"
          return unless path = constant(args[0]?)
          at = Place.new(Noir::URLPath.join_absorbing(at.path, path), true, at.inline && !literal(args[0]).nil?)
        end
        children = args.last? if args.size > own
        trace(children, at) if children && TS.node_type(children) != "object" # options
      end

      private def constant(node : Node?) : String?
        return if node.nil?
        literal(node).try { |inline| return inline }
        @constant = true
        value = string(node)
        @unread ||= value.nil?
        @unresolved ||= @unread
        value
      end

      # `absorb`: `node` sits directly under a `prefix()` (layouts pass it
      # through), whose `joinRoutePaths` absorbs a child's leading `/`.
      private def walk(node : LibTreeSitter::TSNode, parent : String, absorb : Bool = false) : Nil
        case Noir::TreeSitter.node_type(node)
        when "identifier"
          name = text(node)
          @ambiguous ||= @declarations[name].size > 1
          if (bound = bound_value(node, name)) && @resolving.add?(name)
            walk(bound, parent, absorb)
            @resolving.delete(name)
          end
          return
        when "variable_declarator"
          if TS.field(node, "name").try { |name| @prefixed.includes?(LibTreeSitter.ts_node_start_byte(name)) }
            kept = @routes.size
            TS.each_named_child(node) { |child| walk(child, parent, absorb) }
            @withheld ||= @routes.size > kept
            @routes.truncate(0, kept)
            return
          end
        when "call_expression"
          case callee_name(node)
          when "route", "index", "layout", "prefix"
            emit(node, parent, absorb)
            return
          when "flatRoutes"
            @flat_routes = true
            return
          end
        end

        Noir::TreeSitter.each_named_child(node) { |child| walk(child, parent, absorb) }
      end

      # The array the name stands for where it is used, else the last one in
      # the file with that name.
      private def bound_value(use : Node, name : String) : Node?
        last = @bindings[name]? || return
        held = visible(use).try(&.value) if @complete
        held && !TS.node_type(held).ends_with?("_declaration") ? held : last
      end

      private def emit(call : LibTreeSitter::TSNode, parent : String, absorb : Bool) : Nil
        args = [] of LibTreeSitter::TSNode
        if arguments = Noir::TreeSitter.field(call, "arguments")
          Noir::TreeSitter.each_named_arg(arguments) { |arg| args << Noir::TreeSitter.unwrap_expression(arg) }
        end
        line = Noir::TreeSitter.node_start_row(call) + 1

        child_parent = parent
        child_absorb = absorb
        case callee_name(call)
        when "route"
          path, file = literal(args[0]?), literal(args[1]?)
          return unless path && file
          # Outside a prefix, an absolute child path must already spell the
          # parent out, so it stands as written.
          child_parent = path.starts_with?('/') && !absorb ? path : Noir::URLPath.join_absorbing(parent, path)
          child_absorb = false
          @routes << Route.new(child_parent, file, line)
        when "index"
          file = literal(args[0]?)
          @routes << Route.new(parent, file, line) if file
          return
        when "prefix"
          path = literal(args[0]?)
          return unless path
          child_parent = Noir::URLPath.join_absorbing(parent, path)
          child_absorb = true
        end

        # Children: the trailing array of route/layout/prefix, a binding to
        # one, or a `defineRoutes`-style callback (Remix's routes adapter).
        return unless children = args.last?
        case Noir::TreeSitter.node_type(children)
        when "array", "identifier", "arrow_function", "function_expression"
          walk(children, child_parent, child_absorb)
        end
      end

      private def callee_name(call : LibTreeSitter::TSNode) : String?
        callee = Noir::TreeSitter.field(call, "function")
        text(callee) if callee && Noir::TreeSitter.node_type(callee) == "identifier"
      end

      # A string or substitution-free template literal. Fragments only:
      # `''` has none, and its raw text is not a path.
      private def literal(node : LibTreeSitter::TSNode?, substitute : Bool = false) : String?
        return unless node
        type = Noir::TreeSitter.node_type(node)
        return unless type == "string" || type == "template_string"
        String.build do |io|
          Noir::TreeSitter.each_named_child(node) do |child|
            case Noir::TreeSitter.node_type(child)
            when "string_fragment"       then io << text(child)
            when "escape_sequence"       then io << Noir::TreeSitter.unescape(text(child))
            when "template_substitution" then io << ((TS.first_named_arg(child).try { |inner| string(inner, number: true) } if substitute) || return)
            end
          end
        end
      end

      private def text(node : LibTreeSitter::TSNode) : String
        Noir::TreeSitter.node_text(node, @source)
      end
    end
  end
end
