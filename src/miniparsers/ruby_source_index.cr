require "./entry_point_syntax"
require "./ruby_string_literal"
require "./ruby_parameter_bindings"
require "./extraction_result_cache"

module Noir
  # Owned syntax records: no TSNode escapes the parse block. All offsets are
  # bytes in the original source, including for files with non-ASCII literals.
  class RubySourceIndex
    alias TS = TreeSitter
    alias AST = EntryPointSyntax

    record Argument, kind : String, text : String, value : String?,
      elements : (Array(Argument) | Array(RubyStringLiteral::Interpolation))? do
      # Containers own argument arrays; dynamic literals own only byte spans.
      # Leaf arguments need neither an empty array nor an extra metadata slot.
      def elements : Array(Argument)
        @elements.as?(Array(Argument)) || [] of Argument
      end

      def interpolations : Array(RubyStringLiteral::Interpolation)?
        @elements.as?(Array(RubyStringLiteral::Interpolation))
      end

      def string_template : String?
        return value if value
        return unless kind == "string" && interpolations
        RubySourceIndex.string_contents(text)
      end

      def path_template : String?
        if spans = interpolations
          return RubyStringLiteral.decode(text, spans) if kind == "string"
          return value.try { |pattern| RubyStringLiteral.regex_template(pattern, spans) } if kind == "regex"
        end
        value
      end

      def values : Array(String)
        values = [] of String
        append_values(values)
        values
      end

      protected def append_values(values : Array(String)) : Nil
        if value = self.value
          values << value
        elsif kind.in?("array", "string_array", "symbol_array")
          elements.each(&.append_values(values))
        end
      end
    end
    record Call, name : String, receiver : String, arguments : Array(Argument),
      line : Int32, start_byte : Int32, end_byte : Int32, body : String?, body_line : Int32,
      ancestors : Array(Int32), owner : String, parameters : Array(String), scope : Int32?, in_method : Bool, has_block : Bool, collection : Argument?, conditional : Bool = false, hook : Int32? = nil do
      def signature : String
        head = receiver.empty? ? name : "#{receiver}.#{name}"
        arguments.empty? ? head : "#{head} #{arguments.join(", ", &.text)}"
      end

      def keyword(name : String) : Argument?
        arguments.each do |arg|
          if arg.kind == "hash"
            arg.elements.each do |pair|
              if value = keyword_pair(pair, name)
                return value
              end
            end
          elsif value = keyword_pair(arg, name)
            return value
          end
        end
        nil
      end

      private def keyword_pair(pair : Argument, name : String) : Argument?
        return unless pair.kind == "pair" && pair.elements.size == 2
        key = pair.elements.first
        pair.elements.last if (key.value || key.text.rchop(':')) == name
      end
    end

    record Method, name : String, line : Int32, body : String, body_line : Int32, visibility : String, parameters : Array(String), start_byte : Int32
    record Type, name : String, superclass : String, line : Int32, methods : Array(Method), scope : Int32
    record Read, receiver : String, arguments : Array(Argument), line : Int32

    record Scope, name : String, superclass : String, nesting : Array(String)

    # A module's `registered` or `included`. `parameter` is nil when it is set again.
    record Hook, owner : String, name : String, parameter : String?

    # Code under one of these may not run.
    BRANCHES = %w[if unless if_modifier unless_modifier conditional case case_match while until while_modifier until_modifier rescue rescue_modifier]

    getter assignments = {} of String => Argument
    getter scopes = [] of Scope
    getter constants = Set(String).new
    getter calls = [] of Call
    getter types = [] of Type
    getter reads = [] of Read
    # `Call#hook` is a position in here, nil for a call that runs apart from it.
    getter hooks = [] of Hook
    @apart = [] of {Int32, Int32} # First and last bytes of each `class << x` and `-> { }`.

    @@cache = Hash(UInt64, RubySourceIndex).new
    @@mutex = Mutex.new

    ExtractionResultCache.register_clearer do
      @@mutex.synchronize { @@cache.clear }
    end

    def self.parse(source : String) : RubySourceIndex
      key = ExtractionResultCache.source_fingerprint(source)
      ExtractionResultCache.fetch(@@cache, key, @@mutex) { new(source) }
    end

    def initialize(source : String)
      TS.parse_ruby(source) { |root| collect(root, source, [] of Int32, nil, false) }
    end

    # Whether `call` runs on another object than the code around it, or later.
    def apart?(call : Call) : Bool
      @apart.any? { |first, last| first <= call.start_byte < last }
    end

    # `source` with a space for each comment.
    def self.uncommented(source : String) : String
      String.build(source.bytesize) do |code|
        at = 0
        TS.parse_ruby(source) do |root|
          TS.walk(root) do |node|
            next unless TS.ruby_node_type(node) == "comment"
            first = LibTreeSitter.ts_node_start_byte(node).to_i
            next if first < at
            code << source.byte_slice(at, first - at) << ' '
            at = LibTreeSitter.ts_node_end_byte(node).to_i
          end
        end
        code << source.byte_slice(at)
      end
    end

    private def collect(node : LibTreeSitter::TSNode, source : String, ancestors : Array(Int32), scope : Int32?, in_method : Bool, conditional = false, hook : Int32? = nil)
      kind = TS.ruby_node_type(node)
      conditional ||= kind.in?(BRANCHES) || (kind == "binary" && AST.field_text(node, "operator", source).in?("&&", "||", "and", "or"))
      owner = scope ? @scopes[scope].name : ""
      if kind.in?("class", "module")
        nesting = scope ? @scopes[scope].nesting : [] of String
        local = AST.field_text(node, "name", source)
        owner = local.starts_with?("::") || owner.empty? ? local.lchop("::") : "#{owner}::#{local}"
        superclass = AST.field_text(node, "superclass", source).lchop('<').strip
        scope = @scopes.size
        @scopes << Scope.new(owner, superclass, [owner] + nesting)
        in_method = false
        if kind == "class"
          superclass = superclass.lchop("::")
          methods = TS.field(node, "body").try { |body| methods_in(body, source) } || [] of Method
          @types << Type.new(owner, superclass, line(node), methods, scope)
        end
      elsif kind.in?("method", "singleton_method")
        hook = (add_hook(node, source, scope, ancestors) unless in_method)
        in_method = true
      elsif kind.in?("singleton_class", "lambda")
        hook = nil
        @apart << {LibTreeSitter.ts_node_start_byte(node).to_i, LibTreeSitter.ts_node_end_byte(node).to_i}
      elsif kind == "scope_resolution"
        @constants << TS.node_text(node, source).lchop("::")
      elsif kind == "call"
        if list = TS.field(node, "arguments")
          args = Array(Argument).new(LibTreeSitter.ts_node_named_child_count(list))
          TS.each_named_arg(list) { |arg| args << argument(arg, source) }
        else
          args = [] of Argument
        end
        block = TS.field(node, "block")
        body = block.try { |part| TS.field(part, "body") }
        receiver = TS.field(node, "receiver")
        collection = argument(receiver, source) if receiver && TS.ruby_node_type(receiver).in?("array", "string_array", "symbol_array", "hash")
        index = @calls.size
        @calls << Call.new(AST.field_text(node, "method", source), receiver.try { |part| RubySourceIndex.receiver_name(part, source) }.to_s, args,
          line(node), LibTreeSitter.ts_node_start_byte(node).to_i, LibTreeSitter.ts_node_end_byte(node).to_i,
          body.try { |part| TS.node_text(part, source) }, body.try { |part| line(part) } || line(node), ancestors.dup, owner, parameters(block, source), scope, in_method, !block.nil?, collection, conditional, hook)
        ancestors << index
      elsif kind == "assignment"
        if (right = TS.field(node, "right")) && TS.ruby_node_type(right).in?("string", "simple_symbol", "array", "symbol_array", "string_array", "hash")
          @assignments[AST.field_text(node, "left", source)] = argument(right, source)
        end
      elsif kind == "element_reference"
        object = TS.field(node, "object")
        args = [] of Argument
        TS.each_named_child(node) do |child|
          next if object.try(&.id) == child.id || TS.ruby_node_type(child) == "comment"
          args << argument(child, source)
        end
        parent = TS.parent(node)
        unless parent && TS.ruby_node_type(parent) == "assignment" && TS.field(parent, "left").try(&.id) == node.id
          @reads << Read.new(object.try { |part| RubySourceIndex.receiver_name(part, source) }.to_s, args, line(node))
        end
      end

      forget_parameter(node, kind, source, hook) if hook
      TS.each_named_child(node) { |child| collect(child, source, ancestors, scope, in_method, conditional, hook) }
      ancestors.pop if kind == "call"
    end

    # `def self.registered(app)`, `def Name.registered(app)`, or the same without
    # a receiver in `class << self`, directly in a module.
    private def add_hook(node : LibTreeSitter::TSNode, source : String, scope : Int32?, ancestors : Array(Int32)) : Int32?
      name = AST.field_text(node, "name", source)
      return unless scope && name.in?("registered", "included") && @types.none?(&.scope.==(scope))
      return if ancestors.any? { |id| @calls[id].scope == scope && @calls[id].has_block }
      owner = @scopes[scope].name
      if TS.ruby_node_type(node) == "singleton_method"
        return unless AST.field_text(node, "object", source).in?("self", owner, owner.split("::").last)
      else
        opened = TS.parent(node).try { |body| TS.ruby_node_type(body) == "singleton_class" ? body : TS.parent(body) }
        return unless opened && TS.ruby_node_type(opened) == "singleton_class" && AST.field_text(opened, "value", source) == "self"
        # A private `registered` is not called.
        return if name == "registered" && source.byte_slice(LibTreeSitter.ts_node_start_byte(opened)...LibTreeSitter.ts_node_start_byte(node)).matches?(/^\s*private\s*$/m)
      end
      first = TS.field(node, "parameters").try { |list| TS.first_named_arg(list) } || return
      return unless TS.ruby_node_type(first) == "identifier"
      @hooks << Hook.new(owner, name, TS.node_text(first, source))
      @hooks.size - 1
    end

    private def forget_parameter(node : LibTreeSitter::TSNode, kind : String, source : String, hook : Int32) : Nil
      field = {"assignment" => "left", "operator_assignment" => "left", "for" => "pattern"}[kind]?
      target = field ? TS.field(node, field) : (node if kind == "exception_variable")
      return unless target && (parameter = @hooks[hook].parameter)
      @hooks[hook] = @hooks[hook].copy_with(parameter: nil) if TS.node_text(target, source).matches?(/(?<![\w.@$:])#{parameter}(?![\w.\[])/)
    end

    private def parameters(node : LibTreeSitter::TSNode?, source : String) : Array(String)
      RubyParameterBindings.names(node.try { |part| TS.field(part, "parameters") }, source)
    end

    # Normalize wrapped receiver chains without touching literal contents.
    def self.receiver_name(node : LibTreeSitter::TSNode, source : String, *, explicit_calls : Bool = false) : String
      if TS.ruby_node_type(node) == "parenthesized_statements" && (inner = wrapped_expression(node))
        if TS.ruby_node_type(inner).in?("identifier", "constant", "self", "scope_resolution", "call", "parenthesized_statements")
          return TS.descend { receiver_name(inner, source, explicit_calls: explicit_calls) } || TS.node_text(node, source)
        end
      end
      if TS.ruby_node_type(node) == "call" && !TS.field(node, "block")
        arguments = TS.field(node, "arguments")
        if arguments.nil? || TS.named_arg_count(arguments) == 0
          if receiver = TS.field(node, "receiver")
            return TS.descend { "#{receiver_name(receiver, source, explicit_calls: explicit_calls)}.#{AST.field_text(node, "method", source)}" } || TS.node_text(node, source)
          elsif explicit_calls
            return "self.#{AST.field_text(node, "method", source)}"
          end
        end
      end
      TS.node_text(node, source)
    end

    def self.wrapped_expression(node : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      inner = nil.as(LibTreeSitter::TSNode?)
      count = 0
      TS.each_named_child(node) do |child|
        next if TS.ruby_node_type(child) == "comment"
        inner = child
        count += 1
      end
      inner if count == 1
    end

    # Parallel assignment wraps its targets in a list. Compound assignment
    # still reads the old value and deliberately does not count as write-only.
    # A for pattern is another write target, including its parallel lists.
    def self.write_only?(node : LibTreeSitter::TSNode) : Bool
      target = node
      parent = TS.parent(target)
      while parent && TS.ruby_node_type(parent).in?("left_assignment_list", "rest_assignment")
        target = parent
        parent = TS.parent(target)
      end
      return false unless parent
      field = case TS.ruby_node_type(parent)
              when "assignment" then "left"
              when "for"        then "pattern"
              else                   return false
              end
      TS.field(parent, field).try(&.id) == target.id
    end

    def self.literal(node : LibTreeSitter::TSNode, source : String) : String?
      kind = TS.ruby_node_type(node)
      case kind
      when "string", "delimited_symbol"
        RubyStringLiteral.static_value(node, source)
      when "chained_string"
        String.build do |io|
          TS.each_named_child(node) do |part|
            next if TS.ruby_node_type(part) == "comment"
            return unless TS.ruby_node_type(part) == "string"
            io << (RubyStringLiteral.static_value(part, source) || return)
          end
        end
      when "simple_symbol"
        TS.node_text(node, source).lchop(':')
      when "bare_symbol", "bare_string", "hash_key_symbol"
        TS.each_named_child(node) { |child| return if TS.ruby_node_type(child) == "interpolation" }
        TS.node_text(node, source)
      end
    end

    def self.string_contents(text : String) : String?
      RubyStringLiteral.contents(text)
    end

    private def argument(node : LibTreeSitter::TSNode, source : String) : Argument
      kind = TS.ruby_node_type(node)
      text = TS.node_text(node, source)
      spans = RubyStringLiteral.interpolations(node) if kind.in?("string", "delimited_symbol")
      value = if kind.in?("string", "delimited_symbol")
                RubyStringLiteral.decode(text) unless spans
              elsif kind == "simple_symbol"
                text.lchop(':')
              elsif kind == "hash_key_symbol"
                text
              else
                RubySourceIndex.literal(node, source)
              end
      kind = "string" if kind == "chained_string" && value
      elements = nil.as(Array(Argument)?)
      if kind.in?("array", "hash", "pair", "string_array", "symbol_array")
        elements = [] of Argument
        TS.each_named_child(node) { |child| elements << argument(child, source) unless TS.ruby_node_type(child) == "comment" }
      elsif kind == "regex"
        position = 0
        value = String.build do |io|
          TS.each_named_child(node) do |child|
            part = TS.node_text(child, source)
            if TS.ruby_node_type(child) == "interpolation"
              (spans ||= [] of RubyStringLiteral::Interpolation) << RubyStringLiteral::Interpolation.new(position, position + part.bytesize)
            end
            io << part
            position += part.bytesize
          end
        end
      end
      Argument.new(kind, text, value, spans || elements)
    end

    private def methods_in(body : LibTreeSitter::TSNode, source : String) : Array(Method)
      methods = [] of Method
      visibility = "public"
      overrides = {} of String => String
      TS.each_named_child(body) do |item|
        kind = TS.ruby_node_type(item)
        if kind == "identifier" && TS.node_text(item, source).in?("private", "protected", "public")
          visibility = TS.node_text(item, source)
        elsif kind == "method"
          methods << method(item, source, visibility)
        elsif kind == "call"
          name = AST.field_text(item, "method", source)
          next unless AST.field_text(item, "receiver", source).empty? && name.in?("private", "protected", "public")
          args = AST.arguments(item)
          if args.empty?
            visibility = name
          else
            args.each do |arg|
              if TS.ruby_node_type(arg) == "method"
                methods << method(arg, source, name)
              elsif method_name = RubySourceIndex.literal(arg, source)
                overrides[method_name] = name
              end
            end
          end
        end
      end
      methods.map! do |decl|
        Method.new(decl.name, decl.line, decl.body, decl.body_line, overrides[decl.name]? || decl.visibility, decl.parameters, decl.start_byte)
      end
    end

    private def method(node : LibTreeSitter::TSNode, source : String, visibility : String) : Method
      body = TS.field(node, "body")
      Method.new(AST.field_text(node, "name", source), line(node),
        body.try { |part| TS.node_text(part, source) }.to_s,
        body.try { |part| line(part) } || line(node), visibility, parameters(node, source), LibTreeSitter.ts_node_start_byte(node).to_i)
    end

    private def line(node : LibTreeSitter::TSNode) : Int32
      LibTreeSitter.ts_node_start_point(node).row.to_i + 1
    end
  end
end
