# Part of Noir::TreeSitterGoRouteExtractor: the verbs a package-level
# methods slice holds (`var writeMethods = []string{http.MethodPost}` read by
# `g.Match(writeMethods, "/config", h)`).
module Noir
  module TreeSitterGoRouteExtractor
    METHODS_VAR_VERBS = %w[GET HEAD POST PUT PATCH DELETE CONNECT OPTIONS TRACE]

    # The verbs `name` holds when the package (`sources`, one per file)
    # binds it exactly once, as a package-level `var name = []string{...}`
    # whose elements are each a verb literal (`"GET"`) or an `http.MethodX`
    # selector, and every other use of the name is the first argument of a
    # `handle_many` call on an Echo router (`g.Match(name, ...)`, see
    # `handle_many_methods_arg?`) or a copy of its elements
    # (`append(other, name...)`). Any other use (an
    # assignment, an element write, a local or parameter of that name, a
    # call that could change it) leaves it unread: nil.
    def package_methods_var(name : String, sources : Array(String), handle_many : Array(String)) : Array(String)?
      # A package that declares its own `append` leaves the builtin unread.
      return if sources.any?(&.matches?(/^func\s+append\s*\(/m))
      verbs = nil
      declarations = 0
      other_use = false
      sources.each do |source|
        next unless source.includes?(name)
        Noir::TreeSitter.parse_go(source) do |root|
          Noir::TreeSitter.walk(root) do |node|
            next unless Noir::TreeSitter.node_type(node) == "identifier" && Noir::TreeSitter.node_text(node, source) == name
            if spec = package_var_spec(node)
              declarations += 1
              verbs = methods_slice_verbs(spec, source)
            elsif !handle_many_methods_arg?(node, source, handle_many) && !append_spread_arg?(node, source)
              other_use = true
            end
          end
        end
        return if other_use || declarations > 1
      end
      verbs if declarations == 1
    end

    # The `var_spec` `id` names when it declares one name at package level.
    private def package_var_spec(id : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      spec = Noir::TreeSitter.parent(id)
      return unless spec && Noir::TreeSitter.node_type(spec) == "var_spec"
      name = Noir::TreeSitter.field(spec, "name")
      return unless name && LibTreeSitter.ts_node_start_byte(name) == LibTreeSitter.ts_node_start_byte(id)
      decl = Noir::TreeSitter.parent(spec)
      decl = Noir::TreeSitter.parent(decl) if decl && Noir::TreeSitter.node_type(decl) == "var_spec_list"
      return unless decl && Noir::TreeSitter.node_type(decl) == "var_declaration"
      file = Noir::TreeSitter.parent(decl)
      spec if file && Noir::TreeSitter.node_type(file) == "source_file"
    end

    # `[]string{...}` of verb literals and `http.MethodX` selectors, as the
    # single value of a single-name spec; nil for anything else.
    private def methods_slice_verbs(spec : LibTreeSitter::TSNode, source : String) : Array(String)?
      names = 0
      Noir::TreeSitter.each_named_child(spec) { |child| names += 1 if Noir::TreeSitter.node_type(child) == "identifier" }
      values = Noir::TreeSitter.field(spec, "value")
      return unless names == 1 && values && Noir::TreeSitter.named_arg_count(values) == 1
      literal = Noir::TreeSitter.first_named_arg(values)
      string_slice_verbs(literal, source) if literal
    end

    # The verbs of a `[]string{...}` literal whose elements are each a verb
    # literal or an `http.MethodX` selector; nil for anything else.
    private def string_slice_verbs(literal : LibTreeSitter::TSNode, source : String) : Array(String)?
      return unless Noir::TreeSitter.node_type(literal) == "composite_literal"
      type = Noir::TreeSitter.field(literal, "type")
      body = Noir::TreeSitter.field(literal, "body")
      return unless type && body && Noir::TreeSitter.node_text(type, source) == "[]string"
      verbs = [] of String
      Noir::TreeSitter.each_named_arg(body) do |element|
        value = Noir::TreeSitter.node_type(element) == "literal_element" ? Noir::TreeSitter.first_named_child(element) : nil
        verb = value.try { |v| methods_slice_element(v, source) }
        return unless verb
        verbs << verb
      end
      verbs.uniq unless verbs.empty?
    end

    private def methods_slice_element(value : LibTreeSitter::TSNode, source : String) : String?
      case Noir::TreeSitter.node_type(value)
      when "interpreted_string_literal", "raw_string_literal"
        verb = decode_string_literal(value, source)
      when "selector_expression"
        text = Noir::TreeSitter.node_text(value, source)
        verb = text.lchop("http.Method").upcase if text.starts_with?("http.Method") && text.matches?(/\Ahttp\.Method[A-Z][a-z]+\z/)
      end
      verb if verb && METHODS_VAR_VERBS.includes?(verb)
    end

    # Whether `id` is spread into the builtin `append` after its first
    # argument (`append([]string{"PATCH"}, name...)`), which copies the
    # elements and leaves `name` as it was.
    private def append_spread_arg?(id : LibTreeSitter::TSNode, source : String) : Bool
      spread = Noir::TreeSitter.parent(id)
      return false unless spread && Noir::TreeSitter.node_type(spread) == "variadic_argument"
      args = Noir::TreeSitter.parent(spread)
      return false unless args && Noir::TreeSitter.node_type(args) == "argument_list"
      first = Noir::TreeSitter.first_named_arg(args)
      return false if first.nil? || LibTreeSitter.ts_node_start_byte(first) == LibTreeSitter.ts_node_start_byte(spread)
      function = Noir::TreeSitter.parent(args).try { |call| Noir::TreeSitter.field(call, "function") }
      !function.nil? && Noir::TreeSitter.node_text(function, source) == "append"
    end

    ECHO_ROUTER_TYPES = %w[*echo.Echo *echo.Group]

    # Whether `operand` is certainly an Echo router or group in a file that
    # imports Echo: a local or parameter typed `*echo.Echo` / `*echo.Group`,
    # or a local bound to `echo.New()` or to `<router>.Group(...)`, or such a
    # `Group` call itself. Package-level receivers and struct fields are not.
    def echo_receiver?(operand : LibTreeSitter::TSNode, source : String, depth : Int32 = 0) : Bool
      return false if depth > 8 || !source.includes?(%("github.com/labstack/echo))
      case Noir::TreeSitter.node_type(operand)
      when "identifier"
        local = Noir::GoBinding.local(Noir::TreeSitter.node_text(operand, source), operand, source)
        return false unless local
        return true if ECHO_ROUTER_TYPES.includes?(local.type)
        kind = Noir::TreeSitter.node_type(local.declaration)
        value = local.value
        !local.parameter && (kind == "short_var_declaration" || kind == "var_spec") && !value.nil? && echo_router_call?(value, source, depth + 1)
      when "call_expression"
        echo_router_call?(operand, source, depth + 1)
      else
        false
      end
    end

    # `echo.New()`, or `<router>.Group(...)` on a router `echo_receiver?` accepts.
    private def echo_router_call?(call : LibTreeSitter::TSNode, source : String, depth : Int32) : Bool
      return false unless Noir::TreeSitter.node_type(call) == "call_expression"
      function = Noir::TreeSitter.field(call, "function")
      args = Noir::TreeSitter.field(call, "arguments")
      return false unless function && args && Noir::TreeSitter.node_type(function) == "selector_expression"
      return Noir::TreeSitter.first_named_arg(args).nil? if Noir::TreeSitter.node_text(function, source) == "echo.New"
      field = Noir::TreeSitter.field(function, "field")
      operand = Noir::TreeSitter.field(function, "operand")
      !field.nil? && !operand.nil? && Noir::TreeSitter.node_text(field, source) == "Group" && echo_receiver?(operand, source, depth)
    end

    # Whether `id` is the first argument of a `<x>.<handle_many>(...)` call
    # whose receiver is certainly an Echo router (see `echo_receiver?`).
    private def handle_many_methods_arg?(id : LibTreeSitter::TSNode, source : String, handle_many : Array(String)) : Bool
      args = Noir::TreeSitter.parent(id)
      return false unless args && Noir::TreeSitter.node_type(args) == "argument_list"
      first = Noir::TreeSitter.first_named_arg(args)
      return false unless first && LibTreeSitter.ts_node_start_byte(first) == LibTreeSitter.ts_node_start_byte(id)
      call = Noir::TreeSitter.parent(args)
      function = call.try { |c| Noir::TreeSitter.field(c, "function") }
      return false unless function && Noir::TreeSitter.node_type(function) == "selector_expression"
      field = Noir::TreeSitter.field(function, "field")
      operand = Noir::TreeSitter.field(function, "operand")
      !field.nil? && !operand.nil? && handle_many.includes?(Noir::TreeSitter.node_text(field, source)) && echo_receiver?(operand, source)
    end
  end
end
