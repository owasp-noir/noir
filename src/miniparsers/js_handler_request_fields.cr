require "./js_ts_ast_helpers"

module Noir
  # Hapi and Elysia expose input containers on the first handler argument.
  # Follow that binding in the existing tree. A field read ends the chain:
  # ctx.query.user.name contributes "user" only.
  class JSHandlerRequestFields
    include JSTSAstHelpers

    alias TS = TreeSitter
    alias Node = LibTreeSitter::TSNode

    getter query_params = [] of String
    getter header_params = [] of String
    getter cookie_params = [] of String
    getter? has_body = false

    # Record only changed bindings. Most nested blocks do not declare an
    # alias, so they need no hash allocation or copy of the outer bindings.
    private class BindingScope
      getter? isolate_writes : Bool
      @previous : Hash(String, Symbol?)?

      def initialize(@isolate_writes : Bool)
      end

      def remember(name : String, value : Symbol?) : Nil
        previous = @previous ||= {} of String => Symbol?
        previous[name] = value unless previous.has_key?(name)
      end

      # Inspect the surviving writes after the arm's lexical scopes have
      # unwound. A missing key means unchanged, a nil value means cleared.
      def changes(bindings : Hash(String, Symbol)) : Hash(String, Symbol?)?
        changed = nil.as(Hash(String, Symbol?)?)
        @previous.try &.each do |name, before|
          value = bindings[name]?
          next if value == before
          (changed ||= {} of String => Symbol?)[name] = value
        end
        changed
      end

      def restore(bindings : Hash(String, Symbol)) : Nil
        @previous.try &.each do |name, value|
          if value
            bindings[name] = value
          else
            bindings.delete(name)
          end
        end
      end
    end

    # Handler visits retain several TSNode values per level. In unoptimized
    # builds that can exhaust a fiber stack before the shared walker limit.
    # Count from handler entry so a long enclosing route chain costs no more.
    MAX_HANDLER_DEPTH = 256
    @depth_limit : Int32 = Fiber.current.noir_ts_walk_depth + MAX_HANDLER_DEPTH

    private def descend(&)
      fiber = Fiber.current
      if fiber.noir_ts_walk_depth >= @depth_limit
        fiber.noir_ts_walk_cutoffs &+= 1
        return
      end
      TS.descend { yield }
    end

    @bindings = {} of String => Symbol
    @scopes = [] of BindingScope

    def initialize(@source : String, @groups : Hash(String, Symbol), handler : Node?)
      return unless handler
      function(handler, :request)
      @query_params.uniq!
      @header_params.uniq!
      @cookie_params.uniq!
    end

    private def function(node, first = nil) : Nil
      # A named function expression sees its own name, even when an outer
      # request binding has that name. Object method keys are not bindings.
      # The root handler has no enclosing aliases to shadow.
      TS.field(node, "name").try { |name| bind(name, nil) } unless first
      if single = TS.field(node, "parameter")
        bind(single, first)
      elsif params = TS.field(node, "parameters")
        TS.each_named_arg(params) do |param|
          # TypeScript wraps even plain parameters. Resolve the wrapper once
          # and skip erased this parameters before consuming the request slot.
          if pattern = TS.field(param, "pattern")
            next if first && TS.node_type(pattern) == "this"
            TS.field(param, "value").try { |default| branch(default) }
            bind(pattern, first)
          else
            bind(param, first)
          end
          first = nil
        end
      end
      if body = TS.field(node, "body")
        if TS.node_type(body) == "statement_block"
          # A function's scope already isolates its entire body. The root
          # handler also has no caller bindings to restore after extraction.
          descend { block_body(body) }
        else
          visit(body)
        end
      end
    end

    private def text(node)
      TS.node_text(node, @source)
    end

    private def literal_key(node) : String?
      node = TS.unwrap_expression(node)
      case TS.node_type(node)
      when "property_identifier", "shorthand_property_identifier_pattern"
        text(node)
      when "string", "template_string"
        TS.each_named_child(node) { |child| return if TS.node_type(child) == "template_substitution" }
        decode_string(node, @source)
      when "number"
        raw = text(node)
        if raw.matches?(/\A(?:0|[1-9][0-9]*)\z/) && (number = raw.to_u64?) && number <= 9_007_199_254_740_991_u64
          raw
        end
      end
    end

    private def member(receiver, key) : Symbol?
      return unless receiver && key
      case receiver
      when :request
        kind = @groups[key]?
        return kind unless kind == :body
        @has_body = true
      when :query  then @query_params << key
      when :header then @header_params << key
      when :cookie then @cookie_params << key
      end
      nil
    end

    private def bind_name(name, value, declaration) : Nil
      if current = @scopes.last?
        previous = @bindings[name]?
        # A declaration must remember even an identical binding, because
        # later assignments to that local must be undone on scope exit.
        @scopes.each do |scope|
          if (declaration && scope.same?(current)) || (scope.isolate_writes? && previous != value)
            scope.remember(name, previous)
          end
        end
      end
      if value
        @bindings[name] = value
      else
        @bindings.delete(name)
      end
    end

    # A nil value shadows any outer binding of the same name, including
    # parameters of callbacks nested inside the handler.
    private def bind(pattern, value, declaration = true) : Nil
      descend do
        case TS.node_type(pattern)
        when "assignment_pattern", "object_assignment_pattern"
          inner = TS.field(pattern, "left")
          default = TS.field(pattern, "right")
          branch(default) if default
          bind(inner, value, declaration) if inner
        when "identifier", "type_identifier", "shorthand_property_identifier_pattern"
          bind_name(text(pattern), value, declaration)
        when "object_pattern"
          TS.each_named_arg(pattern) do |entry|
            if TS.node_type(entry) == "rest_pattern"
              # A copied field container still has input keys. A whole
              # request rest object needs excluded-group tracking first.
              rest = value.in?(:query, :header, :cookie) ? value : nil
              TS.each_named_arg(entry) { |item| bind(item, rest, declaration) }
              next
            end
            key = TS.field(entry, "key") || TS.field(entry, "left") || entry
            if TS.node_type(key) == "computed_property_name"
              key = TS.first_named_arg(key) || next
              visit(key)
            end
            target = TS.field(entry, "value") || entry
            bind(target, member(value, literal_key(key)), declaration)
          end
        when "member_expression", "subscript_expression"
          # Destructuring writes the leaf, but evaluates its base and index.
          visit(pattern, skip_key: true)
        when "array_pattern", "rest_pattern"
          TS.each_named_arg(pattern) { |item| bind(item, nil, declaration) }
        end
      end
    end

    private def scoped(preserve_writes = false, &)
      scope = BindingScope.new(!preserve_writes)
      @scopes << scope
      begin
        yield scope
      ensure
        scope.restore(@bindings)
        @scopes.pop
      end
    end

    private def visit(node : Node, skip_key = false, kind = TS.node_type(node)) : Symbol?
      descend do
        case kind
        when "parenthesized_expression", "as_expression", "satisfies_expression", "non_null_expression", "type_assertion"
          node = TS.unwrap_expression(node)
          kind = TS.node_type(node)
        end
        read(node, kind, skip_key)
      end
    end

    # A skipped branch must leave its incoming aliases available to siblings.
    # A braced branch already restores them in the statement_block visitor.
    private def branch(node) : Symbol?
      kind = TS.node_type(node)
      return visit(node, kind: kind) if kind == "statement_block"
      scoped { visit(node, kind: kind) }
    end

    # Evaluate both arms from the same incoming state. Expression results
    # and assignments need separate joins (e.g. a comma expression).
    private def arm(node)
      scoped do |scope|
        kind = TS.node_type(node)
        exits = false
        value = nil.as(Symbol?)
        if kind.in?("statement_block", "if_statement", "return_statement", "throw_statement")
          exits = statement(node, kind)
        else
          value = visit(node, kind: kind)
        end
        {value, exits, scope.changes(@bindings)}
      end
    end

    private def conditional(node) : NamedTuple(value: Symbol?, exits: Bool)
      TS.field(node, "condition").try { |condition| visit(condition) }
      consequence = TS.field(node, "consequence") || return {value: nil, exits: false}
      alternative = TS.field(node, "alternative")
      if alternative && TS.node_type(alternative) == "else_clause"
        alternative = TS.first_named_arg(alternative)
      end
      unless alternative
        branch(consequence)
        return {value: nil, exits: false}
      end

      left, left_exits, then_writes = arm(consequence)
      right, right_exits, else_writes = arm(alternative)
      return {value: nil, exits: true} if left_exits && right_exits
      if left_exits || right_exits
        # A direct return or throw cannot reach the next statement.
        writes = left_exits ? else_writes : then_writes
        writes.try &.each { |name, value| bind_name(name, value, false) }
      elsif then_writes && else_writes
        # Keep possible incoming aliases for one-sided writes. When both
        # paths replace an alias, its old kind is no longer possible.
        then_writes.each do |name, value|
          next unless else_writes.has_key?(name)
          bind_name(name, value == else_writes[name] ? value : nil, false)
        end
      end
      {value: left == right ? left : nil, exits: false}
    end

    private def for_loop(node) : Nil
      TS.field(node, "initializer").try { |init| visit(init) }
      TS.field(node, "condition").try { |condition| visit(condition) }
      scoped do
        TS.field(node, "body").try { |body| statement(body) }
        TS.field(node, "increment").try { |increment| visit(increment) }
      end
    end

    private def block_body(node) : Bool
      # Function and class names shadow outer bindings throughout the
      # block, including before a class leaves its temporal dead zone.
      # With no siblings there are no earlier or later reads to shadow.
      if LibTreeSitter.ts_node_named_child_count(node) > 1
        TS.each_named_child(node) do |child|
          if TS.node_type(child).in?("function_declaration", "generator_function_declaration", "class_declaration")
            TS.field(child, "name").try { |name| bind(name, nil) }
          end
        end
      end
      exits = false
      TS.each_named_child(node) do |child|
        kind = TS.node_type(child)
        # Function declarations remain callable from before the exit.
        next if exits && !kind.in?("function_declaration", "generator_function_declaration")
        exits = true if statement(child, kind)
      end
      exits
    end

    # Preserve assignments from blocks reached in sequence with their siblings.
    private def statement(node, kind = TS.node_type(node)) : Bool
      case kind
      when "statement_block"
        !!descend { scoped(preserve_writes: true) { block_body(node) } }
      when "if_statement"
        !!descend { conditional(node)[:exits] }
      else
        visit(node, kind: kind)
        kind.in?("return_statement", "throw_statement")
      end
    end

    private def declare(node, kind) : Nil
      lexical = kind == "lexical_declaration"
      TS.each_named_child(node) do |child|
        next unless TS.node_type(child) == "variable_declarator"
        target = TS.field(child, "name") || next
        value = TS.field(child, "value").try { |rhs| visit(rhs) }
        bind(target, value, lexical)
      end
    end

    private def assign(node) : Symbol?
      target = TS.field(node, "left") || return
      target = TS.unwrap_expression(target)
      # Resolve a property reference before the RHS can reassign its base.
      property = TS.node_type(target).in?("member_expression", "subscript_expression")
      visit(target, skip_key: true) if property
      value = TS.field(node, "right").try { |rhs| visit(rhs) }
      bind(target, value, declaration: false) unless property
      value
    end

    private def binary(node) : Symbol?
      lhs = TS.field(node, "left") || return
      left = visit(lhs)
      operator = TS.field(node, "operator").try { |op| text(op) }
      right = TS.field(node, "right") || return
      if operator == "in"
        receiver = visit(right)
        member(receiver, literal_key(lhs)) if receiver
      elsif operator.in?("??", "||", "&&")
        # A known request or field map is a truthy object.
        return operator == "&&" ? visit(right) : left if left
        branch(right)
      else
        visit(right)
      end
      nil
    end

    private def compound(node) : Symbol?
      target = TS.field(node, "left") || return
      target = TS.unwrap_expression(target)
      value = visit(target)
      operator = TS.field(node, "operator").try { |op| text(op) }
      right = TS.field(node, "right") || return
      if operator.in?("||=", "??=", "&&=")
        unless value
          branch(right)
          return
        end
        return value unless operator == "&&="
        value = visit(right)
      else
        visit(right)
        value = nil
      end
      bind(target, value, declaration: false) if TS.node_type(target) == "identifier"
      value
    end

    private def object_copy(node) : Symbol?
      # Only a single spread preserves the entire set of input keys.
      # With additional entries a local value might override a key.
      copied = nil.as(Symbol?)
      count = 0
      TS.each_named_arg(node) do |entry|
        count += 1
        if TS.node_type(entry) == "spread_element"
          copied = TS.first_named_arg(entry).try { |item| visit(item) }
        else
          visit(entry)
        end
      end
      copied if count == 1 && copied.in?(:query, :header, :cookie)
    end

    private def read(node, kind, skip_key) : Symbol?
      case kind
      when "type_alias_declaration", "interface_declaration", "type_annotation", "type_arguments", "type_parameters", "type_query"
        # TypeScript type queries describe types; they do not evaluate
        # request objects or read wire fields at runtime.
        return
      when "identifier"
        return @bindings[text(node)]?
      when "member_expression"
        receiver = TS.field(node, "object").try { |obj| visit(obj) }
        return if skip_key || !receiver
        property = TS.field(node, "property") || return
        return member(receiver, text(property)) if TS.node_type(property) == "property_identifier"
      when "subscript_expression"
        receiver = TS.field(node, "object").try { |obj| visit(obj) }
        index = TS.field(node, "index") || return
        if receiver && !skip_key && (key = literal_key(index))
          return member(receiver, key)
        end
        visit(index)
      when "lexical_declaration", "variable_declaration"
        declare(node, kind)
      when "assignment_expression"
        return assign(node)
      when "binary_expression"
        return binary(node)
      when "if_statement", "ternary_expression"
        return conditional(node)[:value]
      when "await_expression"
        return TS.first_named_arg(node).try { |argument| visit(argument) }
      when "sequence_expression"
        value = nil.as(Symbol?)
        TS.each_named_arg(node) { |argument| value = visit(argument) }
        return value
      when "augmented_assignment_expression"
        return compound(node)
      when "update_expression"
        argument = TS.field(node, "argument") || return
        argument = TS.unwrap_expression(argument)
        visit(argument)
        bind(argument, nil, declaration: false) if TS.node_type(argument) == "identifier"
      when "object"
        return object_copy(node)
      when "call_expression"
        TS.field(node, "function").try { |callee| visit(callee, skip_key: true) }
        TS.field(node, "arguments").try { |args| visit(args) }
      when "unary_expression"
        deleting = TS.field(node, "operator").try { |op| text(op) } == "delete"
        TS.field(node, "argument").try { |arg| visit(arg, skip_key: deleting) }
      when "arrow_function", "function_expression", "function_declaration",
           "generator_function", "generator_function_declaration"
        scoped { function(node) }
      when "method_definition"
        if name = TS.field(node, "name")
          visit(name) if TS.node_type(name) == "computed_property_name"
        end
        scoped { function(node) }
      when "class", "class_declaration"
        scoped do
          TS.field(node, "name").try { |name| bind(name, nil) }
          TS.each_named_child(node) { |child| visit(child) }
        end
      when "finally_clause"
        TS.field(node, "body").try { |body| statement(body) }
      when "catch_clause"
        scoped { function(node) }
      when "for_in_statement"
        TS.field(node, "right").try { |rhs| visit(rhs) }
        declaration = TS.field(node, "kind").try { |declaration| text(declaration) }
        # The iterable may be empty. Do not overwrite the pre-loop binding
        # outside this speculative traversal of an iteration.
        scoped do
          TS.field(node, "left").try { |lhs| bind(lhs, nil, declaration: declaration.in?("let", "const")) }
          TS.field(node, "body").try { |body| visit(body) }
        end
      when "switch_case", "switch_default"
        scoped { TS.each_named_child(node) { |child| visit(child) } }
      when "do_statement"
        TS.field(node, "body").try { |body| statement(body) }
        TS.field(node, "condition").try { |condition| visit(condition) }
      when "while_statement"
        TS.field(node, "condition").try { |condition| visit(condition) }
        TS.field(node, "body").try { |body| branch(body) }
      when "for_statement"
        initializer = TS.field(node, "initializer")
        if initializer && TS.node_type(initializer) == "lexical_declaration"
          scoped(preserve_writes: true) { for_loop(node) }
        else
          for_loop(node)
        end
      when "statement_block"
        # A branch, loop or exception block may never execute. Keep its
        # writes isolated when the caller has no matching alternative.
        scoped { block_body(node) }
      else
        TS.each_named_child(node) { |child| visit(child) }
      end
      nil
    end
  end
end
