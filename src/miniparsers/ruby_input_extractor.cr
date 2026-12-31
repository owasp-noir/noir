require "./ruby_source_index"

module Noir
  # One handler-local provenance walk, shared by collection and body readers.
  # Bindings contain owned names/types; native nodes stay inside parse_ruby.
  class RubyInputExtractor
    alias TS = TreeSitter
    alias AST = EntryPointSyntax
    alias Node = LibTreeSitter::TSNode
    alias Bindings = Hash(String, String)
    alias Changes = Hash(String, String?)

    record Parameter, name : String, type : String
    # Distinguish an unknown local value from a not-yet-initialized local.
    UNKNOWN           = "\0"
    FALSEY            = "\0falsey"
    TRUTHY            = "\0truthy"
    ACCESSORS         = {"[]", "fetch", "dig", "fetch_values", "values_at", "slice", "slice!", "key?", "has_key?", "include?", "member?", "assoc", "delete", "extract!"}
    PLURAL_ACCESSORS  = {"fetch_values", "values_at", "slice", "slice!", "extract!"}
    IDENTITY_WRAPPERS = %w[dup clone freeze itself]
    HASH_WRAPPERS     = %w[to_h to_hash compact]
    RAW_READERS       = %w[read gets readline readpartial read_nonblock sysread]

    @reads = [] of Parameter
    @calls = [] of Parameter
    @read_keys : Set(Parameter)?
    @call_keys : Set(Parameter)?
    @descendants = {} of String => Set(String)
    @track_unknown = false
    @track_truth = false
    @recording = false
    @changes : Changes?
    @helpers : Array(String)?
    @value_depth = 0
    @choices : Hash(UInt64, Bool?)?
    @returns : Hash(UInt64, Bindings)?

    def initialize(@bindings : Bindings, @body : Bool = false, @separate_calls : Bool = false, @helpers : Array(String)? = nil)
      @bindings.each { |receiver, type| register_descendants(receiver) if input_type?(type) }
    end

    def extract(source : String) : Array(Parameter)
      @track_unknown = source.includes?("||=") || source.includes?("&&=")
      @track_truth = @track_unknown || source.includes?("||") || source.includes?("&&") || source.includes?(" or ") || source.includes?(" and ") ||
                     source.matches?(/\b(?:if|unless|elsif|while|until)\b|[?!]/)
      TS.parse_ruby(source) { |root| visit(root, source) }
      @calls.each { |param| @reads << param unless @read_keys.try(&.includes?(param)) }
      @reads
    end

    private def visit(node : Node, source : String) : Nil
      kind = TS.ruby_node_type(node)
      case kind
      when "method", "singleton_method", "class", "module", "singleton_class"
        return
      when "block", "do_block", "lambda"
        scoped(node, source)
        return
      when "if", "unless", "elsif", "conditional", "if_modifier", "unless_modifier"
        conditional(node, source, kind)
        return
      when "case", "case_match"
        alternatives(node, source)
        return
      when "rescue_modifier"
        completed = branch { descend(TS.field(node, "body"), source) }
        fallback = branch { descend(TS.field(node, "handler"), source) }
        apply(join(completed, fallback))
        return
      when "while", "until", "while_modifier", "until_modifier"
        loop_body(node, source, kind)
        return
      when "for"
        descend(TS.field(node, "value"), source)
        changes = branch do
          if pattern = TS.field(node, "pattern")
            invalidate_targets(pattern, source)
            descend(pattern, source)
          end
          descend(TS.field(node, "body"), source)
        end
        apply(join(changes, nil))
        return
      when "rescue"
        changes = branch do
          if variable = TS.field(node, "variable").try { |part| TS.first_named_arg(part) }
            mark_unknown(TS.node_text(variable, source))
          end
          TS.each_named_child(node) { |child| visit(child, source) }
        end
        apply(join(changes, nil))
        return
      when "in_clause"
        capture_pattern(node, source)
      when "match_pattern", "test_pattern"
        descend(TS.field(node, "value"), source)
        capture_pattern(node, source)
        return
      when "binary"
        op = AST.field_text(node, "operator", source)
        if op.in?("&&", "||", "and", "or")
          binary(node, source, op)
          return
        end
      when "assignment", "operator_assignment"
        return if assignment(node, source, kind == "operator_assignment")
      when "element_reference"
        unless RubySourceIndex.write_only?(node)
          if object = TS.field(node, "object")
            # The usual object[key] needs no cursor or argument recount.
            if LibTreeSitter.ts_node_named_child_count(node) == 2 &&
               TS.ruby_node_type(LibTreeSitter.ts_node_named_child(node, 1)) != "splat_argument"
              key = LibTreeSitter.ts_node_named_child(node, 1)
              add(key, binding(object, source), source, @reads)
              TS.each_named_child(node) { |child| visit(child, source) }
              return
            end
            arguments = AccessorArguments.new
            TS.each_named_arg(node) do |child|
              next if child.id == object.id
              arguments.add(child)
            end
            if arguments.valid?("[]") && (key = arguments.nodes.first?)
              add(key, binding(object, source), source, @reads)
            end
          end
        end
      when "call"
        method = AST.field_text(node, "method", source)
        if ACCESSORS.includes?(method) && (object = TS.field(node, "receiver"))
          if type = binding(object, source)
            self.class.each_accessor_key(node, method) do |key|
              add(key, type, source, @separate_calls ? @calls : @reads)
            end
          end
        end
      end
      TS.each_named_child(node) { |child| visit(child, source) }
      assign_multiple(node, source) if kind.in?("assignment", "operator_assignment")
    end

    private def descend(node : Node?, source : String) : Nil
      TS.descend { visit(node, source) } if node
    end

    private def evaluate(node : Node?, source : String) : Nil
      return unless node
      @value_depth += 1
      begin
        descend(node, source)
      ensure
        @value_depth -= 1
      end
    end

    private def binary(node : Node, source : String, op : String) : Nil
      left = TS.field(node, "left")
      evaluate(left, source)
      value = left.try { |part| truth(part, source) }
      remember_choice(node, value)
      left_value = returned_value(left, source) if @value_depth > 0
      right = TS.field(node, "right")
      run_when = op.in?("&&", "and")
      if !value.nil? && value != run_when
        remember_return(node, left_value) if left_value
        declare_locals(right, source)
      else
        right_value = nil.as(Bindings?)
        logical(value, run_when) do
          descend(right, source)
          right_value = returned_value(right, source) if @value_depth > 0
        end
        if left_value && right_value
          remember_return(node, value.nil? ? common_assignments(left_value, right_value) : right_value)
        end
      end
    end

    # Save only the first old value of each changed name. Read-only paths
    # allocate no log. Roll back before evaluating a sibling, reusing the log
    # for the outgoing values. Only committed changes enter the outer log.
    private def branch(&) : Changes?
      outer = @changes
      recording = @recording
      @recording = true
      @changes = nil
      yield
      changes = @changes
      if changes
        changes.each do |name, previous|
          changes[name] = @bindings[name]?
          replace(name, previous)
        end
      end
      @changes = outer
      @recording = recording
      changes
    end

    private def put(name : String, value : String?) : Nil
      previous = @bindings[name]?
      return if value == previous
      if @recording
        log = @changes ||= Changes.new
        log[name] = previous unless log.has_key?(name)
      end
      replace(name, value)
    end

    private def replace(name : String, value : String?) : Nil
      if value
        @bindings[name] = value
        register_descendants(name) if name.includes?('.')
      else
        @bindings.delete(name)
        offset = name.byte_index('.')
        while offset
          @descendants[name.byte_slice(0, offset)]?.try(&.delete(name))
          offset = name.byte_index('.', offset + 1)
        end
      end
    end

    private def apply(changes : Changes?) : Nil
      changes.try &.each { |name, value| put(name, value) }
    end

    # Absence from a log means the incoming value survived on that path.
    # A present nil means an explicit deletion.
    private def join(left : Changes?, right : Changes?) : Changes?
      left, right = right, nil unless left
      return unless left
      left.each do |name, value|
        other = right && right.has_key?(name) ? right[name] : @bindings[name]?
        left[name] = common(value, other)
      end
      right.try &.each do |name, value|
        left[name] = common(value, @bindings[name]?) unless left.has_key?(name)
      end
      left
    end

    private def common(a : String?, b : String?) : String?
      return a if a == b
      return FALSEY if (a == FALSEY && b.nil?) || (b == FALSEY && a.nil?)
      return TRUTHY if state_truth(a) == true && state_truth(b) == true
      UNKNOWN
    end

    private def scoped(node : Node, source : String) : Nil
      names = RubyParameterBindings.names(TS.field(node, "parameters"), source)
      changes = branch do
        names.each { |name| mark_unknown(name) }
        TS.each_named_child(node) { |child| visit(child, source) }
      end
      changes.try &.reject! do |receiver, _|
        !@bindings.has_key?(receiver) || names.any? { |name| rooted?(receiver, name) }
      end
      apply(join(changes, nil))
    end

    private def conditional(node : Node, source : String, kind : String) : Nil
      declare_modifier_assignment(TS.field(node, "body"), source) if kind.in?("if_modifier", "unless_modifier")
      condition = TS.field(node, "condition")
      evaluate(condition, source)
      value = condition.try { |part| truth(part, source) }
      remember_choice(node, value)
      value = !value if !value.nil? && kind.in?("unless", "unless_modifier")
      yes = TS.field(node, "consequence") || TS.field(node, "body")
      no = TS.field(node, "alternative")
      unless value.nil?
        if value
          descend(yes, source)
          remember_return(node, returned_value(yes, source)) if @value_depth > 0
          declare_locals(no, source)
        else
          declare_locals(yes, source)
          descend(no, source)
          remember_return(node, returned_value(no, source)) if @value_depth > 0
        end
        return
      end
      yes_value = nil.as(Bindings?)
      no_value = nil.as(Bindings?)
      consequence = branch do
        descend(yes, source)
        yes_value = returned_value(yes, source) if @value_depth > 0
      end
      alternative = branch do
        descend(no, source)
        no_value = returned_value(no, source) if @value_depth > 0
      end
      remember_return(node, common_assignments(yes_value, no_value)) if yes_value && no_value
      apply(join(consequence, alternative))
    end

    private def loop_body(node : Node, source : String, kind : String) : Nil
      body = TS.field(node, "body")
      declare_modifier_assignment(body, source) if kind.in?("while_modifier", "until_modifier")
      # Only begin/end modifiers are post-test loops. An ordinary modifier
      # tests its condition before evaluating the expression it guards.
      post = kind.in?("while_modifier", "until_modifier") && body.try { |part| TS.ruby_node_type(part) == "begin" }
      descend(body, source) if post
      condition = TS.field(node, "condition")
      evaluate(condition, source)
      value = condition.try { |part| truth(part, source) }
      run_when = kind.in?("while", "while_modifier")
      if !value.nil? && value != run_when
        declare_locals(body, source)
        return
      end
      changes = branch { descend(body, source) }
      apply(join(changes, nil))
    end

    # Modifier assignment targets are parsed before their guards. A new
    # helper-named local is therefore nil when the guard first reads it.
    # Restrict this to leading assignments, with no preceding expressions.
    private def declare_modifier_assignment(node : Node?, source : String) : Nil
      return unless @helpers && node
      kind = TS.ruby_node_type(node)
      if kind == "parenthesized_statements"
        inner = RubySourceIndex.wrapped_expression(node) || return
        TS.descend { declare_modifier_assignment(inner, source) }
      elsif kind.in?("assignment", "operator_assignment")
        if left = TS.field(node, "left")
          declare_targets(left, source)
        end
      end
    end

    # Skipping execution does not undo Ruby's lexical local declarations.
    # An existing local keeps its value; only an implicit helper becomes a
    # newly declared nil local. Blocks and declarations own their new locals.
    private def declare_locals(node : Node?, source : String) : Nil
      return unless node && @helpers
      kind = TS.ruby_node_type(node)
      return if kind.in?("block", "do_block", "lambda", "method", "singleton_method", "class", "module", "singleton_class")
      target = case kind
               when "assignment", "operator_assignment" then TS.field(node, "left")
               when "for"                               then TS.field(node, "pattern")
               when "exception_variable"                then TS.first_named_arg(node)
               end
      declare_targets(target, source) if target
      if kind.in?("match_pattern", "test_pattern", "in_clause") && (pattern = TS.field(node, "pattern"))
        capture(pattern, source, declare_only: true)
      end
      TS.each_named_child(node) { |child| declare_locals(child, source) }
    end

    private def declare_targets(node : Node, source : String) : Nil
      kind = TS.ruby_node_type(node)
      if kind == "identifier"
        declare_name(TS.node_text(node, source))
      elsif kind.in?("left_assignment_list", "rest_assignment", "destructured_left_assignment")
        TS.each_named_child(node) { |child| declare_targets(child, source) }
      end
    end

    private def declare_name(name : String) : Nil
      put(name, FALSEY) if @helpers.try(&.includes?(name)) && !@bindings.has_key?(name)
    end

    # A selected arm can reassign the condition's variables. Preserve its
    # earlier value only while evaluating an assignment's return value.
    private def remember_choice(node : Node, value : Bool?) : Nil
      return if @value_depth == 0
      (@choices ||= Hash(UInt64, Bool?).new)[node.id.address] = value
    end

    private def choice(node : Node, condition : Node?, source : String) : Bool?
      if choices = @choices
        return choices.fetch(node.id.address) { condition.try { |part| truth(part, source) } }
      end
      condition.try { |part| truth(part, source) }
    end

    private def returned_value(node : Node?, source : String) : Bindings
      node ? assigned_value(node, "", source) : {"" => FALSEY}
    end

    private def remember_return(node : Node, value : Bindings) : Nil
      (@returns ||= Hash(UInt64, Bindings).new)[node.id.address] = value
    end

    private def alternatives(node : Node, source : String) : Nil
      descend(TS.field(node, "value"), source)
      merged = nil.as(Changes?)
      first = true
      has_else = false
      TS.each_named_child(node) do |child|
        kind = TS.ruby_node_type(child)
        next unless kind.in?("when", "in", "in_clause", "else")
        has_else ||= kind == "else"
        changes = branch { visit(child, source) }
        merged = first ? changes : join(merged, changes)
        first = false
      end
      apply(has_else ? merged : join(merged, nil))
    end

    private def capture_pattern(node : Node, source : String) : Nil
      pattern = TS.field(node, "pattern") || return
      capture(pattern, source)
    end

    private def capture(node : Node, source : String, declare_only : Bool = false) : Nil
      case TS.ruby_node_type(node)
      when "identifier"
        name = TS.node_text(node, source)
        declare_only ? declare_name(name) : mark_unknown(name)
      when "keyword_pattern"
        if value = TS.field(node, "value")
          TS.descend { capture(value, source, declare_only) }
        elsif key = TS.field(node, "key")
          name = TS.node_text(key, source)
          declare_only ? declare_name(name) : mark_unknown(name)
        end
      when "hash_pattern", "array_pattern", "find_pattern", "as_pattern", "alternative_pattern", "splat_parameter", "hash_splat_parameter"
        TS.each_named_child(node) { |child| capture(child, source, declare_only) }
      end
    end

    private def rooted?(receiver : String, name : String) : Bool
      receiver == name || (receiver.starts_with?(name) && receiver.byte_at?(name.bytesize) == '.'.ord)
    end

    private def invalidate(name : String) : Nil
      put(name, nil)
      @descendants.delete(name).try(&.each { |receiver| put(receiver, nil) })
    end

    # Index only dotted receivers. Ordinary locals never require a scan of
    # the other locals when they are copied, reassigned or defaulted.
    private def register_descendants(receiver : String) : Nil
      offset = receiver.byte_index('.')
      while offset
        prefix = receiver.byte_slice(0, offset)
        (@descendants[prefix] ||= Set(String).new) << receiver
        offset = receiver.byte_index('.', offset + 1)
      end
    end

    private def input_type?(type : String?) : Bool
      !!(type && type != UNKNOWN && type != FALSEY && type != TRUTHY)
    end

    private def raw_type?(type : String?) : Bool
      type.in?("raw", "raw_io", "raw_string")
    end

    private def truth(name : String) : Bool?
      type = @bindings[name]?
      value = state_truth(type)
      return value unless value.nil?
      true if @descendants[name]?.try(&.any? { |receiver| input_type?(@bindings[receiver]?) })
    end

    private def state_truth(type : String?) : Bool?
      return false if type == FALSEY
      return true if type == TRUTHY
      # Parsed JSON and nullable raw reads can be falsey. Rack streams and
      # completed String reads are truthy, including empty strings.
      true if input_type?(type) && !type.in?("json", "raw")
    end

    private def truth(node : Node, source : String) : Bool?
      if result = @returns.try(&.[node.id.address]?)
        value = state_truth(result[""]?)
        return value unless value.nil?
        return true if result.any? { |path, type| path.starts_with?('.') && input_type?(type) }
        return
      end
      case TS.ruby_node_type(node)
      when "nil", "false"                                                         then false
      when "true", "integer", "float", "string", "simple_symbol", "array", "hash" then true
      when "parenthesized_statements", "begin", "then", "else", "body_statement"
        inner = expression_value(node) || return
        TS.descend { truth(inner, source) }
      when "assignment"
        left = TS.field(node, "left") || return
        truth(receiver_name(left, source)) if TS.ruby_node_type(left) == "identifier"
      when "unary"
        return unless AST.field_text(node, "operator", source).in?("!", "not")
        operand = TS.field(node, "operand") || return
        value = TS.descend { truth(operand, source) }
        !value unless value.nil?
      when "binary"
        op = AST.field_text(node, "operator", source)
        return unless op.in?("&&", "||", "and", "or")
        left = TS.field(node, "left") || return
        right = TS.field(node, "right") || return
        value = choice(node, left, source)
        run_when = op.in?("&&", "and")
        return value if !value.nil? && value != run_when
        other = TS.descend { truth(right, source) }
        value.nil? ? (other if other == !run_when) : other
      when "identifier"
        truth(receiver_name(node, source))
      when "call"
        value = truth(receiver_name(node, source))
        value.nil? ? state_truth(binding(node, source)) : value
      end
    end

    # Ruby returns the final expression of a sequence. Rescue/ensure need a
    # control-flow join of their own, so do not infer their return value here.
    private def expression_value(node : Node) : Node?
      last = nil.as(Node?)
      TS.each_named_child(node) do |child|
        kind = TS.ruby_node_type(child)
        next if kind == "comment"
        return if kind.in?("rescue", "ensure", "else")
        last = child
      end
      last
    end

    # An uncertain RHS may contribute reads but cannot unconditionally
    # change any binding, including a different variable assigned inside it.
    private def logical(value : Bool?, run_when : Bool, &) : Nil
      if value.nil?
        changes = branch { yield }
        apply(join(changes, nil))
      elsif value == run_when
        yield
      end
    end

    private def assignment(node : Node, source : String, compound : Bool) : Bool
      left = TS.field(node, "left") || return false
      right = TS.field(node, "right") || return false
      op = compound ? AST.field_text(node, "operator", source) : "="
      unless TS.ruby_node_type(left) == "identifier"
        return false unless op.in?("||=", "&&=")
        descend(left, source)
        changes = branch { descend(right, source) }
        apply(join(changes, nil))
        return true
      end
      name = TS.node_text(left, source)
      if @helpers.try(&.includes?(name)) && !@bindings.has_key?(name)
        put(name, FALSEY)
      end
      if compound
        if op.in?("||=", "&&=")
          # Assignment syntax declares a local even when a helper method
          # with the same spelling is in scope.
          initialized = @bindings.has_key?(name) || @descendants[name]?.try(&.present?)
          value = initialized ? truth(name) : false
          if !value.nil? && value != (op == "&&=")
            declare_locals(right, source)
          else
            logical(value, op == "&&=") { assign_local(name, right, source) }
          end
        else
          descend(right, source)
          mark_unknown(name)
        end
      else
        assign_local(name, right, source)
      end
      true
    end

    private def assign_local(name : String, right : Node, source : String) : Nil
      kind = TS.ruby_node_type(right)
      if kind.in?("integer", "float", "nil", "true", "false", "simple_symbol")
        invalidate(name)
        if @track_truth || @helpers.try(&.includes?(name))
          put(name, kind.in?("nil", "false") ? FALSEY : TRUTHY)
        end
        return
      end
      evaluate(right, source)
      if kind.in?("array", "hash", "string")
        invalidate(name)
        put(name, TRUTHY) if @track_truth || @helpers.try(&.includes?(name))
        return
      end
      additions = assigned(right, name, source)
      mark_unknown(name)
      additions.each { |receiver, type| put(receiver, type) }
    end

    private def mark_unknown(name : String) : Nil
      invalidate(name)
      put(name, UNKNOWN) if @track_unknown || @helpers.try(&.includes?(name))
    end

    private def invalidate_targets(node : Node, source : String) : Nil
      if TS.ruby_node_type(node) == "identifier"
        mark_unknown(TS.node_text(node, source))
      elsif TS.ruby_node_type(node).in?("left_assignment_list", "rest_assignment", "destructured_left_assignment")
        TS.each_named_arg(node) { |child| invalidate_targets(child, source) }
      end
    end

    private def receiver_name(node : Node, source : String) : String
      name = RubySourceIndex.receiver_name(node, source, explicit_calls: !@helpers.nil?)
      if helpers = @helpers
        root = name.includes?('.') ? name.partition('.').first : name
        return "self.#{name}" if helpers.includes?(root) && !@bindings.has_key?(root)
      end
      name
    end

    private def assigned(node : Node, name : String, source : String) : Bindings
      if result = @returns.try(&.[node.id.address]?)
        return result.transform_keys { |path| name + path }
      end
      if object = identity_receiver(node, source)
        return assigned_value(object, name, source)
      end
      kind = TS.ruby_node_type(node)
      if kind.in?("parenthesized_statements", "begin", "then", "else", "body_statement") && (inner = expression_value(node))
        return TS.descend { assigned(inner, name, source) } || Bindings.new
      end
      if kind.in?("conditional", "if", "unless", "elsif")
        condition = TS.field(node, "condition") || return Bindings.new
        value = choice(node, condition, source)
        value = !value if kind == "unless" && !value.nil?
        yes = TS.field(node, "consequence")
        no = TS.field(node, "alternative")
        return assigned_value(yes, name, source) if value == true
        no_value = no ? assigned_value(no, name, source) : {name => FALSEY}
        return no_value if value == false
        return common_assignments(assigned_value(yes, name, source), no_value)
      elsif kind == "binary" && (op = AST.field_text(node, "operator", source)).in?("&&", "||", "and", "or")
        left = TS.field(node, "left")
        right = TS.field(node, "right")
        value = choice(node, left, source)
        return assigned_value(value == op.in?("&&", "and") ? right : left, name, source) unless value.nil?
        return common_assignments(assigned_value(left, name, source), assigned_value(right, name, source))
      end
      result = Bindings.new
      # A nested assignment evaluates to the value now held by its target.
      if TS.ruby_node_type(node) == "assignment" && (target = TS.field(node, "left")) && TS.ruby_node_type(target) == "identifier"
        node = target
      end
      receiver = receiver_name(node, source)
      @descendants[receiver]?.try(&.each do |path|
        type = @bindings[path]?
        result["#{name}#{path.byte_slice(receiver.bytesize)}"] = type if type && input_type?(type)
      end)
      if (state = @bindings[receiver]?) && state.in?(FALSEY, TRUTHY)
        result[name] = state
      elsif type = binding(node, source, receiver)
        result[name] = type
      elsif @track_truth && !(value = truth(node, source)).nil?
        result[name] = value ? TRUTHY : FALSEY
      end
      result
    end

    private def assigned_value(node : Node?, name : String, source : String) : Bindings
      return Bindings.new unless node
      TS.descend { assigned(node, name, source) } || Bindings.new
    end

    private def common_assignments(left : Bindings, right : Bindings) : Bindings
      left.reject! do |name, type|
        value = right[name]?.try { |other| common(type, other) }
        left[name] = value if value
        value.nil? || value == UNKNOWN
      end
    end

    private def assign_multiple(node : Node, source : String) : Nil
      left = TS.field(node, "left") || return
      return unless TS.ruby_node_type(left) == "left_assignment_list"
      right = TS.field(node, "right") || return
      additions = Bindings.new
      if TS.ruby_node_type(right).in?("right_assignment_list", "array")
        targets = [] of Node
        values = [] of Node
        TS.each_named_arg(left) { |part| targets << part }
        TS.each_named_arg(right) { |part| values << part }
        if targets.size == values.size && targets.all? { |part| TS.ruby_node_type(part) == "identifier" } &&
           values.none? { |part| TS.ruby_node_type(part) == "splat_argument" }
          targets.each_with_index { |part, at| additions.merge!(assigned(values[at], TS.node_text(part, source), source)) }
        end
      end
      invalidate_targets(left, source)
      additions.each { |receiver, type| put(receiver, type) }
    end

    private def add(key : Node, type : String?, source : String, result : Array(Parameter)) : Nil
      return unless type
      return if raw_type?(type)
      name = RubySourceIndex.literal(key, source) || return
      return if name.empty?
      if type == "rack_env"
        return unless name.starts_with?("HTTP_") && name != "HTTP_VERSION"
        name = name.lchop("HTTP_").split('_').map(&.capitalize).join('-')
        type = "header"
      end
      parameter = Parameter.new(name, type)
      return if result.last? == parameter
      seen = result.same?(@calls) ? (@call_keys ||= Set(Parameter).new) : (@read_keys ||= Set(Parameter).new)
      result << parameter if seen.add?(parameter)
    end

    private def binding(node : Node, source : String, known_receiver : String? = nil) : String?
      if TS.ruby_node_type(node) == "parenthesized_statements"
        inner = RubySourceIndex.wrapped_expression(node) || return
        return TS.descend { binding(inner, source) }
      end
      receiver = known_receiver || receiver_name(node, source)
      if type = @bindings[receiver]?
        return input_type?(type) ? type : nil
      end
      return unless TS.ruby_node_type(node) == "call"
      method = AST.field_text(node, "method", source)
      object = TS.field(node, "receiver") || return
      arguments = TS.field(node, "arguments")
      simple = !TS.field(node, "block") && (arguments.nil? || TS.named_arg_count(arguments) == 0)
      if simple && (IDENTITY_WRAPPERS.includes?(method) || HASH_WRAPPERS.includes?(method))
        type = TS.descend { binding(object, source) }
        return type if IDENTITY_WRAPPERS.includes?(method) || !raw_type?(type)
      end
      return unless @body
      if RAW_READERS.includes?(method)
        if raw_type?(TS.descend { binding(object, source) })
          nullable = method.in?("gets", "read_nonblock") || (method == "read" && arguments && TS.named_arg_count(arguments) > 0)
          return nullable ? "raw" : "raw_string"
        end
      elsif method.in?("to_s", "to_str") && simple
        type = TS.descend { binding(object, source) }
        # IO#to_s describes the stream; it does not read its bytes.
        return "raw_string" if type.in?("raw", "raw_string")
      end
      parser = RubySourceIndex.receiver_name(object, source).lchop("::")
      format = if method.in?("parse", "parse!", "load") && parser == "JSON"
                 "json"
               elsif method.in?("parse_query", "parse_nested_query") && parser == "Rack::Utils"
                 "form"
               elsif method == "parse_query" && parser == "WEBrick::HTTPUtils"
                 "form"
               end
      return unless format
      arguments = TS.field(node, "arguments") || return
      argument = TS.first_named_arg(arguments) || return
      format if raw_type?(TS.descend { binding(argument, source) })
    end

    private def identity_receiver(node : Node, source : String) : Node?
      return unless TS.ruby_node_type(node) == "call" && IDENTITY_WRAPPERS.includes?(AST.field_text(node, "method", source))
      arguments = TS.field(node, "arguments")
      return if TS.field(node, "block") || (arguments && TS.named_arg_count(arguments) > 0)
      TS.field(node, "receiver")
    end

    def self.each_accessor_key(node : Node, method : String, & : Node ->)
      arguments = TS.field(node, "arguments") || return
      if splatted?(arguments)
        expanded = AccessorArguments.new
        TS.each_named_arg(arguments) { |key| expanded.add(key) }
        return unless PLURAL_ACCESSORS.includes?(method) || expanded.valid?(method)
        expanded.nodes.each do |key|
          yield key
          break unless PLURAL_ACCESSORS.includes?(method)
        end
        return
      end
      unless PLURAL_ACCESSORS.includes?(method)
        count = LibTreeSitter.ts_node_named_child_count(arguments).to_i
        valid = method == "fetch" ? count.in?(1, 2) : method == "dig" ? count > 0 : count == 1
        unless valid
          # Comments are named children too. Recount only the uncommon shape.
          count = TS.named_arg_count(arguments)
          valid = method == "fetch" ? count.in?(1, 2) : method == "dig" ? count > 0 : count == 1
        end
        unless valid
          dynamic = false
          TS.each_named_arg(arguments) { |key| dynamic ||= TS.ruby_node_type(key) == "splat_argument" }
          return unless dynamic
        end
      end
      TS.each_named_arg(arguments) do |key|
        yield key
        break unless PLURAL_ACCESSORS.includes?(method)
      end
    end

    private def self.splatted?(arguments : Node) : Bool
      if LibTreeSitter.ts_node_named_child_count(arguments) == 1
        return TS.ruby_node_type(LibTreeSitter.ts_node_named_child(arguments, 0)) == "splat_argument"
      end
      found = false
      TS.each_named_arg(arguments) do |key|
        found = true if TS.ruby_node_type(key) == "splat_argument"
        break if found
      end
      found
    end

    # Borrowed nodes live only for this accessor inside its parse block.
    # Unknown splats occupy an uncertain position; regular nested arrays
    # remain single keys. Expansion never evaluates Ruby expressions.
    private class AccessorArguments
      MAX_KEYS  =  256
      MAX_STEPS = 1024
      getter nodes = [] of Node
      @known = 0
      @dynamic = false
      @truncated = false
      @remaining = MAX_STEPS

      def add(node : Node) : Nil
        if @nodes.size >= MAX_KEYS || @remaining <= 0
          @truncated = true
          return
        end
        @remaining -= 1
        kind = TS.ruby_node_type(node)
        if kind == "splat_argument" && (value = TS.first_named_arg(node)) && (array = literal_array(value))
          TS.each_named_arg(array) do |part|
            visited = TS.descend do
              add(part)
              true
            end
            @truncated = true unless visited
            break if @truncated
          end
        else
          @nodes << node
          if kind == "splat_argument"
            @dynamic = true
          else
            @known += 1
          end
        end
      end

      def valid?(method : String) : Bool
        return false if @truncated
        maximum = method == "fetch" ? 2 : method == "dig" ? Int32::MAX : 1
        @known <= maximum && (@dynamic || @known > 0)
      end

      private def literal_array(node : Node) : Node?
        kind = TS.ruby_node_type(node)
        return node if kind == "array"
        return unless kind == "parenthesized_statements"
        inner = RubySourceIndex.wrapped_expression(node) || return
        TS.descend { literal_array(inner) }
      end
    end
  end
end
