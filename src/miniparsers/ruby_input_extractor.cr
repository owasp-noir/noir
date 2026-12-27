require "./ruby_source_index"

module Noir
  # One handler-local provenance walk, shared by collection and body readers.
  # Bindings contain owned names/types; native nodes stay inside parse_ruby.
  class RubyInputExtractor
    alias TS = TreeSitter
    alias AST = EntryPointSyntax
    alias Node = LibTreeSitter::TSNode
    alias Bindings = Hash(String, String)

    record Parameter, name : String, type : String
    # Distinguish an unknown local value from a not-yet-initialized local.
    UNKNOWN          = "\0"
    FALSEY           = "\0falsey"
    ACCESSORS        = {"[]", "fetch", "dig", "fetch_values", "values_at", "slice", "slice!", "key?", "has_key?", "include?", "member?"}
    PLURAL_ACCESSORS = {"fetch_values", "values_at", "slice", "slice!"}

    @reads = [] of Parameter
    @calls = [] of Parameter
    @descendants = {} of String => Set(String)
    @track_unknown = false

    def initialize(@bindings : Bindings, @body : Bool = false, @separate_calls : Bool = false)
      rebuild_descendants
    end

    def extract(source : String) : Array(Parameter)
      @track_unknown = source.includes?("||=")
      TS.parse_ruby(source) { |root| visit(root, source) }
      @reads.concat(@calls).uniq!
    end

    private def visit(node : Node, source : String) : Nil
      kind = TS.node_type(node)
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
        before = @bindings.dup
        descend(TS.field(node, "body"), source)
        completed = @bindings
        @bindings = before
        rebuild_descendants
        descend(TS.field(node, "handler"), source)
        intersect!(completed)
        return
      when "while", "until", "while_modifier", "until_modifier", "for", "rescue"
        before = @bindings.dup
        if variable = TS.field(node, "variable").try { |part| TS.first_named_arg(part) }
          mark_unknown(TS.node_text(variable, source))
        end
        if kind == "for" && (pattern = TS.field(node, "pattern"))
          invalidate_targets(pattern, source)
        end
        TS.each_named_child(node) { |child| visit(child, source) }
        intersect!(before)
        return
      when "binary"
        if AST.field_text(node, "operator", source).in?("&&", "||", "and", "or")
          descend(TS.field(node, "left"), source)
          before = @bindings.dup
          descend(TS.field(node, "right"), source)
          intersect!(before)
          return
        end
      when "assignment", "operator_assignment"
        return if literal_assignment(node, source, kind == "operator_assignment")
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
      assign(node, source) if kind.in?("assignment", "operator_assignment")
    end

    private def descend(node : Node?, source : String) : Nil
      TS.descend { visit(node, source) } if node
    end

    # Blocks may run zero times, and new locals do not escape their block.
    # Explicit parameters/local declarations restore the outer value exactly.
    private def scoped(node : Node, source : String) : Nil
      before = @bindings.dup
      names = RubyParameterBindings.names(TS.field(node, "parameters"), source)
      names.each { |name| mark_unknown(name) }
      TS.each_named_child(node) { |child| visit(child, source) }
      intersect!(before)
      @bindings.reject! { |receiver, _| !before.has_key?(receiver) || names.any? { |name| rooted?(receiver, name) } }
      before.each do |receiver, type|
        @bindings[receiver] = type if names.any? { |name| rooted?(receiver, name) }
      end
      rebuild_descendants
    end

    private def conditional(node : Node, source : String) : Nil
      descend(TS.field(node, "condition"), source)
      before = @bindings.dup
      descend(TS.field(node, "consequence") || TS.field(node, "body"), source)
      consequence = @bindings
      @bindings = before
      rebuild_descendants
      descend(TS.field(node, "alternative"), source)
      intersect!(consequence)
    end

    private def alternatives(node : Node, source : String) : Nil
      descend(TS.field(node, "value"), source)
      before = @bindings.dup
      merged = nil.as(Bindings?)
      has_else = false
      TS.each_named_child(node) do |child|
        kind = TS.node_type(child)
        next unless kind.in?("when", "in", "in_clause", "else")
        has_else ||= kind == "else"
        @bindings = before.dup
        rebuild_descendants
        visit(child, source)
        intersect!(merged) if merged
        merged = @bindings
      end
      @bindings = merged || before
      intersect!(before) unless has_else
    end

    # A provenance is certain after a join only when every path agrees.
    private def intersect!(other : Bindings) : Nil
      @bindings.each do |receiver, type|
        incoming = other[receiver]?
        @bindings[receiver] = UNKNOWN unless incoming == type || (type == FALSEY && incoming.nil?)
      end
      other.each do |receiver, type|
        @bindings[receiver] = type == FALSEY ? FALSEY : UNKNOWN unless @bindings.has_key?(receiver)
      end
      rebuild_descendants
    end

    private def rooted?(receiver : String, name : String) : Bool
      receiver == name || (receiver.starts_with?(name) && receiver.byte_at?(name.bytesize) == '.'.ord)
    end

    private def invalidate(name : String) : Nil
      @bindings.delete(name)
      @descendants.delete(name).try(&.each { |receiver| @bindings.delete(receiver) })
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

    private def rebuild_descendants : Nil
      @descendants.clear
      @bindings.each do |receiver, type|
        register_descendants(receiver) if input_type?(type)
      end
    end

    private def input_type?(type : String?) : Bool
      !!(type && type != UNKNOWN && type != FALSEY)
    end

    private def proven?(name : String) : Bool
      type = @bindings[name]?
      return true if input_type?(type)
      @descendants[name]?.try(&.any? do |receiver|
        value = @bindings[receiver]?
        input_type?(value)
      end) || false
    end

    # Primitive RHS values cannot carry a request. Avoid walking two leaf
    # nodes, constructing empty alias maps, and decoding their text twice.
    private def literal_assignment(node : Node, source : String, compound : Bool) : Bool
      left = TS.field(node, "left") || return false
      return false unless TS.node_type(left) == "identifier"
      right = TS.field(node, "right") || return false
      kind = TS.node_type(right)
      return false unless kind.in?("integer", "float", "nil", "true", "false", "simple_symbol")
      name = TS.node_text(left, source)
      operator = compound ? AST.field_text(node, "operator", source) : "="
      return true if operator == "||=" && proven?(name)
      uncertain = operator == "||=" && @bindings.has_key?(name) && @bindings[name]? != FALSEY
      mark_unknown(name)
      if @track_unknown && !uncertain && kind.in?("nil", "false") && operator.in?("=", "||=", "&&=")
        @bindings[name] = FALSEY
      end
      true
    end

    private def mark_unknown(name : String) : Nil
      invalidate(name)
      @bindings[name] = UNKNOWN if @track_unknown
    end

    private def invalidate_targets(node : Node, source : String) : Nil
      if TS.node_type(node) == "identifier"
        mark_unknown(TS.node_text(node, source))
      elsif TS.node_type(node).in?("left_assignment_list", "rest_assignment", "destructured_left_assignment")
        TS.each_named_arg(node) { |child| invalidate_targets(child, source) }
      end
    end

    private def assigned(node : Node, name : String, source : String) : Bindings
      result = Bindings.new
      receiver = RubySourceIndex.receiver_name(node, source)
      @descendants[receiver]?.try(&.each do |path|
        type = @bindings[path]?
        result["#{name}#{path.byte_slice(receiver.bytesize)}"] = type if type && input_type?(type)
      end)
      if @bindings[receiver]? == FALSEY
        result[name] = FALSEY
      elsif type = binding(node, source)
        result[name] = type
      end
      result
    end

    private def assign(node : Node, source : String) : Nil
      left = TS.field(node, "left") || return
      right = TS.field(node, "right") || return
      operator = AST.field_text(node, "operator", source)
      name = TS.node_text(left, source)
      return if operator == "||=" && proven?(name)
      additions = Bindings.new
      if operator.empty? || operator == "=" || (operator == "||=" && (!@bindings.has_key?(name) || @bindings[name]? == FALSEY))
        if TS.node_type(left) == "identifier"
          additions = assigned(right, name, source)
        elsif TS.node_type(left) == "left_assignment_list" && TS.node_type(right) == "right_assignment_list"
          targets = [] of Node
          values = [] of Node
          TS.each_named_arg(left) { |part| targets << part }
          TS.each_named_arg(right) { |part| values << part }
          if targets.size == values.size && targets.all? { |part| TS.node_type(part) == "identifier" }
            targets.each_with_index { |part, at| additions.merge!(assigned(values[at], TS.node_text(part, source), source)) }
          end
        end
      end
      invalidate_targets(left, source)
      @bindings.merge!(additions)
      additions.each { |receiver, type| register_descendants(receiver) if input_type?(type) }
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

    private def binding(node : Node, source : String) : String?
      if TS.node_type(node) == "parenthesized_statements"
        inner = RubySourceIndex.wrapped_expression(node) || return
        return TS.descend { binding(inner, source) }
      end
      receiver = RubySourceIndex.receiver_name(node, source)
      if type = @bindings[receiver]?
        return input_type?(type) ? type : nil
      end
      return unless @body && TS.node_type(node) == "call"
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
