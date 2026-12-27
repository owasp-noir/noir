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
    UNKNOWN          = "\0"
    FALSEY           = "\0falsey"
    TRUTHY           = "\0truthy"
    ACCESSORS        = {"[]", "fetch", "dig", "fetch_values", "values_at", "slice", "slice!", "key?", "has_key?", "include?", "member?"}
    PLURAL_ACCESSORS = {"fetch_values", "values_at", "slice", "slice!"}

    @reads = [] of Parameter
    @calls = [] of Parameter
    @descendants = {} of String => Set(String)
    @track_unknown = false
    @track_truth = false
    @recording = false
    @changes : Changes?
    @helpers : Array(String)?

    def initialize(@bindings : Bindings, @body : Bool = false, @separate_calls : Bool = false, @helpers : Array(String)? = nil)
      @bindings.each { |receiver, type| register_descendants(receiver) if input_type?(type) }
    end

    def extract(source : String) : Array(Parameter)
      @track_unknown = source.includes?("||=") || source.includes?("&&=")
      @track_truth = @track_unknown || source.includes?("||") || source.includes?("&&") || source.includes?(" or ") || source.includes?(" and ")
      TS.parse_ruby(source) { |root| visit(root, source) }
      @reads.concat(@calls).uniq!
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
        conditional(node, source)
        return
      when "case", "case_match"
        alternatives(node, source)
        return
      when "rescue_modifier"
        completed = branch { descend(TS.field(node, "body"), source) }
        fallback = branch { descend(TS.field(node, "handler"), source) }
        apply(join(completed, fallback))
        return
      when "while", "until", "while_modifier", "until_modifier", "for", "rescue"
        changes = branch do
          if variable = TS.field(node, "variable").try { |part| TS.first_named_arg(part) }
            mark_unknown(TS.node_text(variable, source))
          end
          if kind == "for" && (pattern = TS.field(node, "pattern"))
            invalidate_targets(pattern, source)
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
          left = TS.field(node, "left")
          descend(left, source)
          logical(left.try { |part| truth(part, source) }, op.in?("&&", "and")) do
            descend(TS.field(node, "right"), source)
          end
          return
        end
      when "assignment", "operator_assignment"
        return if assignment(node, source, kind == "operator_assignment")
      when "element_reference"
        unless RubySourceIndex.write_only?(node)
          if object = TS.field(node, "object")
            key = nil.as(Node?)
            TS.each_named_arg(node) { |child| key ||= child unless child.id == object.id }
            add(key, binding(object, source), source, @reads) if key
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

    private def conditional(node : Node, source : String) : Nil
      descend(TS.field(node, "condition"), source)
      consequence = branch { descend(TS.field(node, "consequence") || TS.field(node, "body"), source) }
      alternative = branch { descend(TS.field(node, "alternative"), source) }
      apply(join(consequence, alternative))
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

    private def capture(node : Node, source : String) : Nil
      case TS.ruby_node_type(node)
      when "identifier"
        mark_unknown(TS.node_text(node, source))
      when "keyword_pattern"
        if value = TS.field(node, "value")
          TS.descend { capture(value, source) }
        elsif key = TS.field(node, "key")
          mark_unknown(TS.node_text(key, source))
        end
      when "hash_pattern", "array_pattern", "find_pattern", "as_pattern", "alternative_pattern", "splat_parameter", "hash_splat_parameter"
        TS.each_named_child(node) { |child| capture(child, source) }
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

    private def truth(name : String) : Bool?
      type = @bindings[name]?
      return false if type == FALSEY
      return true if type == TRUTHY
      # JSON can decode to false or nil. Request collections are truthy.
      return true if input_type?(type) && type != "json"
      true if @descendants[name]?.try(&.any? { |receiver| input_type?(@bindings[receiver]?) })
    end

    private def truth(node : Node, source : String) : Bool?
      case TS.ruby_node_type(node)
      when "nil", "false"                                                         then false
      when "true", "integer", "float", "string", "simple_symbol", "array", "hash" then true
      when "identifier", "call", "parenthesized_statements"
        truth(receiver_name(node, source))
      end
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
          logical(value, op == "&&=") { assign_local(name, right, source) }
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
      descend(right, source)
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
      if TS.ruby_node_type(node) == "parenthesized_statements" && (inner = RubySourceIndex.wrapped_expression(node))
        return TS.descend { assigned(inner, name, source) } || Bindings.new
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
      end
      result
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
      return unless type && type != "raw"
      name = RubySourceIndex.literal(key, source) || return
      return if name.empty?
      if type == "rack_env"
        return unless name.starts_with?("HTTP_") && name != "HTTP_VERSION"
        name = name.lchop("HTTP_").split('_').map(&.capitalize).join('-')
        type = "header"
      end
      result << Parameter.new(name, type)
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
      return unless @body && TS.ruby_node_type(node) == "call"
      method = AST.field_text(node, "method", source)
      object = TS.field(node, "receiver") || return
      arguments = TS.field(node, "arguments")
      if method == "read" || (method == "to_s" && !TS.field(node, "block") && (arguments.nil? || TS.named_arg_count(arguments) == 0))
        return "raw" if TS.descend { binding(object, source) } == "raw"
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
      format if TS.descend { binding(argument, source) } == "raw"
    end

    def self.each_accessor_key(node : Node, method : String, & : Node ->)
      arguments = TS.field(node, "arguments") || return
      TS.each_named_arg(arguments) do |key|
        yield key
        break unless PLURAL_ACCESSORS.includes?(method)
      end
    end
  end
end
