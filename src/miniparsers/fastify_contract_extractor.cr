require "../ext/tree_sitter/tree_sitter"
require "./js_static_string"

module Noir::FastifyContractExtractor
  alias Node = LibTreeSitter::TSNode

  record Entry, method : String, url : String, line : Int32
  alias Table = Hash(String, Entry)

  record Helper, offset : Int32, export_name : String?, factory : Bool, key_index : Int32
  record Lookup, table_name : String, table : Table?, literal_key : String?, helper : Helper?, url_property : String
  record Call, mount_offset : Int32?, line : Int32, keys : Array(String?)

  # A plugin may destructure these methods and call them without a dot.
  # Keep TS type arguments and optional calls. Comments are already blank.
  def self.auxiliary_call?(source : String) : Bool
    source.matches?(/\b(?:register|route|query)\s*(?:\?\.\s*)?(?:[(<)!]|as\b|satisfies\b)/)
  end

  # The shared parser owns plain shorthand routes. The auxiliary reader
  # contributes plugin registrations, route configs, QUERY, schemas and
  # slash handling for a literal root with options.
  def self.needs_facts?(source : String, query_enabled : Bool = true) : Bool
    # A database query alone cannot register the opt-in HTTP verb.
    return true if query_enabled ? auxiliary_call?(source) : source.matches?(/\b(?:register|route)\b/)
    source.matches?(%r{\bschema\b|['"`]/['"`]})
  end

  # Only AST values are inspected. The caller supplies imported bindings
  # and keeps the extracted facts after the tree is closed.
  class Syntax
    FUNCTIONS = {"function_declaration", "function_expression", "arrow_function"}

    @scopes = Hash(Tuple(Int32, String), Hash(String, Node)).new

    def initialize(@source : String)
    end

    # One budget for the whole expression prevents exponential expansion
    # when a chain of constants references each previous value twice.
    @remaining = 0

    # Never emit just the left operand of an unresolved URL. Both sides
    # must be static strings. Bound recursion on malformed input.
    def route_string(node : Node) : String?
      @remaining = 64
      static_string(node, 0)
    end

    private def static_string(node : Node, depth : Int32) : String?
      return if depth >= 16 || @remaining == 0
      @remaining -= 1
      node = unwrap(node)
      if node_type(node).in?("identifier", "shorthand_property_identifier")
        value = constant_binding(node) || return
        return static_string(value, depth + 1)
      end
      if node_type(node) == "template_string"
        return value if value = literal(node)
        return template_string(node, depth)
      end
      return literal(node) unless node_type(node) == "binary_expression"
      operator = TreeSitter.field(node, "operator") || return
      return unless text(operator) == "+"
      left = TreeSitter.field(node, "left") || return
      right = TreeSitter.field(node, "right") || return
      lhs = static_string(left, depth + 1) || return
      rhs = static_string(right, depth + 1) || return
      lhs + rhs
    end

    private def template_string(node : Node, depth : Int32) : String?
      part = String::Builder.new
      String.build do |io|
        TreeSitter.each_named_child(node) do |child|
          case node_type(child)
          when "string_fragment", "escape_sequence"
            part << text(child)
          when "template_substitution"
            io << (JSStringLiteral.decode("`" + part.to_s + "`") || return)
            part = String::Builder.new
            expr = TreeSitter.first_named_arg(child) || return
            io << (static_string(expr, depth + 1) || return)
          else
            return
          end
        end
        io << (JSStringLiteral.decode("`" + part.to_s + "`") || return)
      end
    end

    # A parameter, destructuring pattern or mutable variable must not
    # borrow a same-named constant from an enclosing scope.
    private def constant_binding(node : Node) : Node?
      value = binding(node) || return
      declarator = expression_parent(value) || return
      return unless node_type(declarator) == "variable_declarator"
      declaration = TreeSitter.parent(declarator) || return
      kind = TreeSitter.field(declaration, "kind") || return
      value if text(kind) == "const"
    end

    # Keep the target in the source tree. Following identifiers here also
    # handles parenthesized and type-asserted local aliases.
    def constant_value(node : Node) : Node?
      node = unwrap(node)
      16.times do
        return node unless node_type(node).in?("identifier", "shorthand_property_identifier")
        node = constant_binding(node) || return
      end
      nil
    end

    def each_method(node : Node, allow_single : Bool, &)
      node = constant_value(node) || return
      if node_type(node) == "array"
        TreeSitter.each_named_arg(node) do |child|
          route_string(child).try { |name| yield name.downcase }
        end
      elsif allow_single
        route_string(node).try { |name| yield name.downcase }
      end
    end

    # A route dedicated to replying 405 with an Allow header describes
    # unsupported methods. Only accept a single, unconditional reply chain.
    def method_rejection?(config : Node) : Bool
      handler = property(config, "handler") || return false
      return false unless node_type(handler) == "arrow_function"
      reply = parameters(handler)[1]? || return false
      return false unless node_type(reply) == "identifier"
      body = TreeSitter.field(handler, "body") || return false
      header = call_receiver(unwrap(body), "send") || return false
      code = call_receiver(header, "header") || return false
      target = call_receiver(code, "code") || return false
      return false unless node_type(target) == "identifier" && text(target) == text(reply)
      args = TreeSitter.field(code, "arguments") || return false
      return false unless TreeSitter.named_arg_count(args) == 1 && TreeSitter.first_named_arg(args).try { |n| text(n) } == "405"
      args = TreeSitter.field(header, "arguments") || return false
      values = [] of String?
      TreeSitter.each_named_arg(args) { |arg| values << literal(arg) }
      return false unless values.size == 2 && values[0].try(&.downcase) == "allow" && values[1]
      # A spread or computed key can override the handler at runtime.
      handlers = 0
      TreeSitter.each_named_child(config) do |item|
        return false unless node_type(item) == "pair"
        key = TreeSitter.field(item, "key").try { |k| property_name(k) } || return false
        return false if key.in?("wsHandler", "websocket")
        handlers += 1 if key == "handler"
      end
      handlers == 1
    end

    private def call_receiver(call : Node, name : String) : Node?
      return unless node_type(call) == "call_expression"
      parts = member(TreeSitter.field(call, "function")) || return
      parts[0] if parts[1] == name
    end

    def lookup(config : Node) : Lookup?
      method = member(property(config, "method")) || return
      url = member(property(config, "url") || property(config, "path")) || return
      return unless method[1] == "method" && {"path", "url"}.includes?(url[1])
      entry = method[0]
      return unless node_type(entry) == "identifier" && text(entry) == text(url[0])
      index = binding(entry) || return
      return unless node_type(index) == "subscript_expression"
      table = TreeSitter.field(index, "object") || return
      key = TreeSitter.field(index, "index") || return
      return unless node_type(table) == "identifier"

      local = binding(table)
      return if local && node_type(local) != "object"
      Lookup.new(text(table), local.try { |obj| entries(obj, url[1]) }, literal(key), helper_for(key), url[1])
    end

    def entries(table : Node, url_property : String) : Table
      result = Table.new
      return result unless node_type(table) == "object"
      TreeSitter.each_named_child(table) do |pair|
        next unless node_type(pair) == "pair"
        key = TreeSitter.field(pair, "key").try { |node| property_name(node) } || next
        value = TreeSitter.field(pair, "value") || next
        method = property(value, "method").try { |node| literal(node) } || next
        url = property(value, url_property).try { |node| literal(node) } || next
        result[key] = Entry.new(method, url, TreeSitter.node_start_row(pair) + 1)
      end
      result
    end

    # Match a call to its lexical function binding, or to the factory that
    # initializes it in `const route = router(app)`.
    def each_call(root : Node, locals : Hash(Int32, Bool), imports : Hash(String, Bool), &block : Int32?, String, Call ->)
      TreeSitter.walk(root) do |node|
        next unless node_type(node) == "call_expression"
        callee = TreeSitter.field(node, "function").try { |fn| unwrap(fn) } || next
        bound = node_type(callee) == "identifier" ? binding(callee) : nil
        target = bound || callee
        factory_call = node_type(target) == "call_expression" ? target : nil
        if factory_call
          callee = TreeSitter.field(factory_call, "function").try { |fn| unwrap(fn) } || next
          bound = node_type(callee) == "identifier" ? binding(callee) : nil
        end
        next unless node_type(callee) == "identifier"
        local_offset = bound.try { |fn| offset(fn) }
        import_name = text(callee)
        factory = local_offset ? locals[local_offset]? : imports[import_name]?
        next if factory.nil? || factory != !factory_call.nil?

        args = [] of String?
        TreeSitter.field(node, "arguments").try do |arguments|
          TreeSitter.each_named_arg(arguments) { |arg| args << literal(arg) }
        end
        block.call(local_offset, import_name, Call.new(factory_call.try { |call| mount_offset(call) }, TreeSitter.node_start_row(node) + 1, args))
      end
    end

    # A factory attaches routes to the instance it was given, even when
    # the returned helper is invoked inside a different plugin.
    private def mount_offset(factory_call : Node) : Int32
      arg = TreeSitter.field(factory_call, "arguments").try { |args| TreeSitter.first_named_arg(args) }
      receiver = arg.try { |node| unwrap(node) }
      return offset(factory_call) unless receiver && node_type(receiver) == "identifier"
      value = binding(receiver) || return offset(factory_call)
      if node_type(value) == "identifier"
        owner = TreeSitter.parent(value)
        while owner && {"required_parameter", "optional_parameter", "formal_parameters", "assignment_pattern"}.includes?(node_type(owner))
          owner = TreeSitter.parent(owner)
        end
        if owner && FUNCTIONS.includes?(node_type(owner))
          body = TreeSitter.field(owner, "body") || owner
          return offset(body)
        end
      end
      offset(value)
    end

    private def helper_for(key : Node) : Helper?
      key = unwrap(key)
      return unless node_type(key) == "identifier"
      parameter = binding(key) || return
      name = text(key)
      ancestor = TreeSitter.parent(key)
      while ancestor
        if FUNCTIONS.includes?(node_type(ancestor))
          index = parameters(ancestor).index { |param| offset(param) == offset(parameter) && text(param) == name }
          return helper(ancestor, index) if index
        end
        ancestor = TreeSitter.parent(ancestor)
      end
    end

    private def helper(fn : Node, key_index : Int32) : Helper?
      parent = expression_parent(fn)
      if parent && node_type(parent) == "return_statement"
        ancestor = TreeSitter.parent(parent)
        while ancestor && !FUNCTIONS.includes?(node_type(ancestor))
          ancestor = TreeSitter.parent(ancestor)
        end
        return named_helper(ancestor, key_index, true) if ancestor
      elsif parent && node_type(parent) == "arrow_function"
        return named_helper(parent, key_index, true)
      end
      named_helper(fn, key_index, false)
    end

    private def named_helper(fn : Node, key_index : Int32, factory : Bool) : Helper?
      parent = expression_parent(fn) || return
      if node_type(parent) == "export_statement" && text(parent).starts_with?("export default")
        return Helper.new(offset(fn), "default", factory, key_index)
      end
      if node_type(fn) == "function_declaration"
        export = parent
      elsif node_type(parent) == "variable_declarator"
        declaration = TreeSitter.parent(parent) || return
        export = TreeSitter.parent(declaration)
      else
        return
      end
      name_node = TreeSitter.field(node_type(fn) == "function_declaration" ? fn : parent, "name") || return
      return unless node_type(name_node) == "identifier"
      export_name = text(name_node) if export && node_type(export) == "export_statement"
      Helper.new(offset(fn), export_name, factory, key_index)
    end

    private def expression_parent(node : Node) : Node?
      parent = TreeSitter.parent(node)
      while parent && {"parenthesized_expression", "as_expression", "satisfies_expression"}.includes?(node_type(parent))
        parent = TreeSitter.parent(parent)
      end
      parent
    end

    def binding(identifier : Node) : Node?
      name = text(identifier)
      scope = TreeSitter.parent(identifier)
      while scope
        type = node_type(scope)
        if type == "statement_block" || type == "program" || type == "method_definition" || FUNCTIONS.includes?(type)
          bindings = @scopes[{offset(scope), type}] ||= scope_bindings(scope, type)
          if value = bindings[name]?
            return value
          end
        end
        scope = TreeSitter.parent(scope)
      end
    end

    private def scope_bindings(scope : Node, type : String) : Hash(String, Node)
      bindings = Hash(String, Node).new
      if type == "method_definition" || FUNCTIONS.includes?(type)
        parameters(scope).each { |pattern| record_pattern(bindings, pattern) }
        return bindings
      end
      TreeSitter.each_named_child(scope) do |child|
        node = child
        if node_type(node) == "export_statement"
          node = TreeSitter.field(node, "declaration") || next
        end
        case node_type(node)
        when "function_declaration"
          TreeSitter.field(node, "name").try { |name| bindings[text(name)] = node }
        when "lexical_declaration", "variable_declaration"
          TreeSitter.each_named_child(node) do |decl|
            name = TreeSitter.field(decl, "name") || next
            if node_type(name) == "identifier"
              bindings[text(name)] = TreeSitter.field(decl, "value").try { |value| unwrap(value) } || name
            else
              record_pattern(bindings, name)
            end
          end
        end
      end
      bindings
    end

    private def record_pattern(bindings : Hash(String, Node), pattern : Node) : Nil
      case node_type(pattern)
      when "identifier", "shorthand_property_identifier_pattern"
        bindings[text(pattern)] = pattern
      when "object_pattern", "array_pattern", "rest_pattern"
        TreeSitter.each_named_child(pattern) { |child| record_pattern(bindings, child) }
      when "assignment_pattern", "object_assignment_pattern"
        TreeSitter.field(pattern, "left").try { |left| record_pattern(bindings, left) }
      when "pair_pattern"
        TreeSitter.field(pattern, "value").try { |value| record_pattern(bindings, value) }
      end
    end

    private def parameters(fn : Node) : Array(Node)
      params = [] of Node
      if single = TreeSitter.field(fn, "parameter")
        params << single
      elsif list = TreeSitter.field(fn, "parameters")
        TreeSitter.each_named_arg(list) do |param|
          params << (TreeSitter.field(param, "pattern") || TreeSitter.field(param, "left") || param)
        end
      end
      params
    end

    private def property(node : Node, name : String) : Node?
      object = unwrap(node)
      return unless node_type(object) == "object"
      value = nil
      TreeSitter.each_named_child(object) do |pair|
        next unless node_type(pair) == "pair"
        key = TreeSitter.field(pair, "key") || next
        value = TreeSitter.field(pair, "value") if property_name(key) == name
      end
      value
    end

    private def member(node : Node?) : Tuple(Node, String)?
      return unless node && node_type(node = unwrap(node)) == "member_expression"
      object = TreeSitter.field(node, "object") || return
      property = TreeSitter.field(node, "property") || return
      {unwrap(object), text(property)}
    end

    private def property_name(node : Node) : String?
      node_type(node) == "property_identifier" ? text(node) : literal(node)
    end

    private def literal(node : Node) : String?
      JSStaticString.value(node, @source)
    end

    private def unwrap(node : Node) : Node
      TreeSitter.unwrap_expression(node)
    end

    private def node_type(node : Node) : String
      TreeSitter.node_type(node)
    end

    private def text(node : Node) : String
      TreeSitter.node_text(node, @source)
    end

    private def offset(node : Node) : Int32
      LibTreeSitter.ts_node_start_byte(node).to_i
    end
  end
end
