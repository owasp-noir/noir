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

    # Track possible sources without allocating a set per binding. None
    # represents a known local object, while nil means an unknown value.
    @[Flags]
    private enum Origin : UInt8
      Request
      Query
      Header
      Cookie
    end

    private alias Writes = Hash(String, Origin?)

    # Record only changed bindings. Most nested blocks do not declare an
    # alias, so they need no hash allocation or copy of the outer bindings.
    private class BindingScope
      getter? isolate_writes : Bool
      @previous : Writes?

      def initialize(@isolate_writes : Bool)
      end

      def remember(name : String, value : Origin?) : Nil
        previous = @previous ||= Writes.new
        previous[name] = value unless previous.has_key?(name)
      end

      # Inspect the surviving writes after the arm's lexical scopes have
      # unwound. A missing key means unchanged, a nil value means cleared.
      def changes(bindings : Hash(String, Origin)) : Writes?
        changed = nil.as(Writes?)
        @previous.try &.each do |name, before|
          value = bindings[name]?
          next if value == before
          (changed ||= Writes.new)[name] = value
        end
        changed
      end

      def restore(bindings : Hash(String, Origin)) : Nil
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

    @bindings = {} of String => Origin
    @scopes = [] of BindingScope

    def initialize(@source : String, @groups : Hash(String, Symbol), handler : Node?)
      return unless handler
      function(handler, Origin::Request)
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

    private def member(receiver, key) : Origin?
      return unless receiver && key
      @query_params << key if receiver.query?
      @header_params << key if receiver.header?
      @cookie_params << key if receiver.cookie?

      # A field read ends the chain. Only the whole request alternative
      # can still resolve to a container at the next level.
      return unless receiver.request?
      case @groups[key]?
      when :query  then return Origin::Query
      when :header then return Origin::Header
      when :cookie then return Origin::Cookie
      when :body   then @has_body = true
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
              rest = value.try { |origin| origin & ~Origin::Request }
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

    private def visit(node : Node, skip_key = false, kind = TS.node_type(node)) : Origin?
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
    private def branch(node) : Origin?
      kind = TS.node_type(node)
      return visit(node, kind: kind) if kind == "statement_block"
      scoped { visit(node, kind: kind) }
    end

    # Apply preceding writes for this path inside the isolated scope.
    # Join expression results separately from assignments (e.g. a comma expression).
    private def arm(node, initial = nil)
      scoped do |scope|
        initial.try &.each { |name, value| bind_name(name, value, false) }
        kind = TS.node_type(node)
        exits = false
        value = nil.as(Origin?)
        if kind.in?("statement_block", "if_statement", "return_statement", "throw_statement")
          exits = statement(node, kind)
        else
          value = visit(node, kind: kind)
        end
        {value, exits, scope.changes(@bindings)}
      end
    end

    # A one-sided write can leave the incoming container in place.
    # If both arms wrote the binding, only their final values survive.
    private def join_writes(left, right) : Nil
      left.try &.each do |name, value|
        if right && right.has_key?(name)
          other = right[name]
          bind_name(name, value && other ? value | other : nil, false)
        else
          join_incoming(name, value)
        end
      end
      right.try &.each do |name, value|
        join_incoming(name, value) unless left.try &.has_key?(name)
      end
    end

    private def join_incoming(name, value) : Nil
      if value && (incoming = @bindings[name]?)
        bind_name(name, incoming | value, false)
      end
    end

    private def conditional(node, positive = nil, negative = nil) : NamedTuple(value: Origin?, exits: Bool)
      condition = TS.field(node, "condition")
      consequence = TS.field(node, "consequence") || return {value: nil, exits: false}
      alternative = TS.field(node, "alternative")
      if alternative && TS.node_type(alternative) == "else_clause"
        alternative = TS.first_named_arg(alternative)
      end
      if condition
        condition = TS.unwrap_expression(condition)
        kind = TS.node_type(condition)
        if kind.in?("true", "false")
          selected = kind == "true" ? consequence : alternative
          return {value: nil, exits: false} unless selected
          return {value: nil, exits: statement(selected)} if TS.node_type(node) == "if_statement"
          return {value: visit(selected), exits: false}
        end
        visit(condition, kind: kind)
      end

      left, left_exits, then_writes = arm(consequence, positive)
      right, right_exits, else_writes = alternative ? arm(alternative, negative) : {nil, false, negative}
      return {value: nil, exits: true} if left_exits && right_exits
      if left_exits || right_exits
        # A direct return or throw cannot reach the next statement.
        writes = left_exits ? else_writes : then_writes
        writes.try &.each { |name, value| bind_name(name, value, false) }
      else
        join_writes(then_writes, else_writes)
      end
      {value: left && right ? left | right : nil, exits: false}
    end

    private def for_loop(node) : Nil
      TS.field(node, "initializer").try { |init| visit(init) }
      TS.field(node, "condition").try { |condition| visit(condition) }
      scoped do
        TS.field(node, "body").try { |body| statement(body) }
        TS.field(node, "increment").try { |increment| visit(increment) }
      end
    end

    # Only bare flags and their negations are stable across adjacent
    # assignments. A second call or a property lookup may differ.
    private def guard_key(node) : {String, Bool}?
      condition = TS.field(node, "condition") || return
      inverted = false
      MAX_HANDLER_DEPTH.times do
        condition = TS.unwrap_expression(condition)
        case TS.node_type(condition)
        when "identifier"
          return {text(condition), inverted}
        when "unary_expression"
          op = TS.field(condition, "operator") || return
          return unless text(op) == "!"
          condition = TS.field(condition, "argument") || return
          inverted = !inverted
        else
          return
        end
      end
      nil
    end

    # Keep the final value per name on each path instead of buffering
    # statements. Reads within a run see earlier writes on that path only.
    private def guarded_assignment(node, flag, writes) : {String, Origin?}?
      return if TS.field(node, "alternative")
      body = TS.field(node, "consequence") || return
      if TS.node_type(body) == "statement_block"
        return unless TS.named_arg_count(body) == 1
        body = TS.first_named_arg(body) || return
      end
      return unless TS.node_type(body) == "expression_statement"
      expr = TS.first_named_arg(body) || return
      expr = TS.unwrap_expression(expr)
      return unless TS.node_type(expr) == "assignment_expression"
      target = TS.field(expr, "left") || return
      return unless TS.node_type(target) == "identifier"
      name = text(target)
      return if name == flag
      rhs = TS.field(expr, "right") || return
      rhs = TS.unwrap_expression(rhs)
      case TS.node_type(rhs)
      when "member_expression", "subscript_expression"
        base = TS.field(rhs, "object") || return
        base = TS.unwrap_expression(base)
        return unless TS.node_type(base) == "identifier"
        property = TS.field(rhs, "property") || TS.field(rhs, "index") || return
        key = literal_key(property) || return
        value = member(guarded_binding(base, writes), key)
      when "object"
        return unless TS.named_arg_count(rhs) == 0
        value = Origin::None
      when "identifier"
        value = guarded_binding(rhs, writes)
      else
        return
      end
      {name, value}
    end

    private def guarded_binding(node, writes) : Origin?
      name = text(node)
      return writes[name] if writes && writes.has_key?(name)
      @bindings[name]?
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
      guard = nil.as(String?)
      positive = negative = nil.as(Writes?)
      TS.each_named_arg(node) do |child|
        kind = TS.node_type(child)
        # Function declarations remain callable from before the exit.
        next if exits && !kind.in?("function_declaration", "generator_function_declaration")
        test = if kind == "if_statement"
                 child
               elsif guard && kind == "return_statement"
                 result = TS.first_named_arg(child).try { |arg| TS.unwrap_expression(arg) }
                 result if result && TS.node_type(result) == "ternary_expression"
               end
        key = test.try { |expr| guard_key(expr) }
        if guard && guard != key.try(&.[0])
          join_writes(positive, negative)
          guard = positive = negative = nil
        end
        if test && key
          flag, inverted = key
          yes, no = inverted ? {negative, positive} : {positive, negative}
          if kind == "if_statement" && (write = guarded_assignment(test, flag, yes))
            guard = flag
            writes = inverted ? (negative ||= Writes.new) : (positive ||= Writes.new)
            name, origin = write
            writes[name] = origin
            next
          end
          # A matching final test can read or exit with a different
          # binding on each path. Join only after visiting its arms.
          if guard
            terminated = descend { conditional(test, yes, no)[:exits] }
            exits = kind == "return_statement" || !!terminated
            guard = positive = negative = nil
            next
          end
        end
        exits = true if statement(child, kind)
      end
      join_writes(positive, negative) if guard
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

    private def assign(node) : Origin?
      target = TS.field(node, "left") || return
      target = TS.unwrap_expression(target)
      # Resolve a property reference before the RHS can reassign its base.
      property = TS.node_type(target).in?("member_expression", "subscript_expression")
      visit(target, skip_key: true) if property
      value = TS.field(node, "right").try { |rhs| visit(rhs) }
      bind(target, value, declaration: false) unless property
      value
    end

    private def binary(node) : Origin?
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

    private def compound(node) : Origin?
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

    private def object_copy(node) : Origin?
      # Only a single spread preserves the entire set of input keys.
      # With additional entries a local value might override a key.
      copied = nil.as(Origin?)
      count = 0
      TS.each_named_arg(node) do |entry|
        count += 1
        if TS.node_type(entry) == "spread_element"
          copied = TS.first_named_arg(entry).try { |item| visit(item) }
        else
          visit(entry)
        end
      end
      count == 1 && copied ? copied & ~Origin::Request : Origin::None
    end

    private def read(node, kind, skip_key) : Origin?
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
        value = nil.as(Origin?)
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
