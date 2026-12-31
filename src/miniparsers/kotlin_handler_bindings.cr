require "../ext/tree_sitter/tree_sitter"

module Noir
  # Shared Kotlin syntax for tracking request aliases in handler bodies.
  module KotlinHandlerBindings
    private alias HandlerTS = Noir::TreeSitter

    private EMPTY_KEYS = Hash(String, String).new
    private record HandlerKeys, constants : Hash(String, String) = EMPTY_KEYS, locals : Hash(String, String) = EMPTY_KEYS

    # Most handlers have one receiver. Allocate the hash only for a second
    # receiver or a local alias. Nested scopes must own their additional names.
    private class Bindings
      getter keys : HandlerKeys

      def initialize(@keys = HandlerKeys.new)
      end

      property receiver : Symbol?
      @name : String?
      # A symbol denotes a request source, a string is an immutable key,
      # and a nil entry masks an outer constant or receiver.
      alias Value = (Symbol | String)?
      @value : Value
      protected setter others : Hash(String, Value)?

      # Escaped and ordinary spellings denote the same Kotlin binding.
      # Preserve spaces within a quoted identifier and keep the common case
      # allocation-free.
      def self.identifier_name(name : String) : String
        name.starts_with?('`') ? name.strip('`') : name
      end

      def empty?
        @name.nil?
      end

      def lookup(name : String) : Value
        name = Bindings.identifier_name(name)
        name == @name ? @value : @others.try(&.[name]?)
      end

      def []?(name : String) : Symbol?
        lookup(name).as?(Symbol)
      end

      def has_key?(name : String)
        name = Bindings.identifier_name(name)
        name == @name || @others.try(&.has_key?(name))
      end

      def []=(name : String, value : Value)
        name = Bindings.identifier_name(name)
        if @name.nil? || name == @name
          @name = name
          @value = value
        else
          (@others ||= Hash(String, Value).new)[name] = value
        end
      end

      def hide(name : String, mask : Bool)
        name = Bindings.identifier_name(name)
        if name == @name || mask
          self[name] = nil
        else
          @others.try(&.delete(name))
        end
      end

      def dup
        copy = super
        copy.others = @others.try(&.dup)
        copy
      end
    end

    # Resolve the entire expression. Templates and additions share the
    # same depth and byte limits. Reject unresolved fragments.
    private def wire_value(node : LibTreeSitter::TSNode, source : String, constants : Hash(String, String), locals : Hash(String, String), depth = 0, bindings : Bindings? = nil) : String?
      return if depth > JvmTsHelpers::KOTLIN_EXPRESSION_DEPTH
      case HandlerTS.kotlin_node_type(node)
      when "simple_identifier", "interpolated_identifier"
        key = Bindings.identifier_name(HandlerTS.node_text(node, source))
        if bindings
          # A project-wide bare name is insufficient evidence in a handler.
          return bindings.lookup(key).as?(String) if bindings.has_key?(key)
          KotlinStringLiteral.render(locals[key]?)
        else
          KotlinStringLiteral.render(locals[key]? || constants[key]?)
        end
      when "navigation_expression"
        key = JvmTsHelpers.kotlin_constant_reference(node, source) || return
        return if bindings && bindings.has_key?(key.partition('.').first)
        KotlinStringLiteral.render(locals[key]? || constants[key]?) || builtin_key(key)
      when "interpolated_expression", "parenthesized_expression"
        return "$" if HandlerTS.node_type?(node, "interpolated_expression") && HandlerTS.node_text(node, source).strip == "'$'"
        if child = HandlerTS.first_named_arg(node)
          wire_value(child, source, constants, locals, depth + 1, bindings)
        end
      when "string_literal", "additive_expression"
        if HandlerTS.node_type?(node, "string_literal")
          if LibTreeSitter.ts_node_named_child_count(node) == 1 && (content = HandlerTS.first_named_arg(node)) && HandlerTS.node_type?(content, "string_content")
            return HandlerTS.kotlin_string_content(content, node, source)
          end
        else
          return unless JvmTsHelpers.kotlin_string_addition?(node)
        end
        value = String::Builder.new
        HandlerTS.each_named_arg(node) do |child|
          part = if HandlerTS.node_type?(child, "string_content")
                   HandlerTS.kotlin_string_content(child, node, source)
                 else
                   wire_value(child, source, constants, locals, depth + 1, bindings)
                 end
          return unless part
          return if value.bytesize + part.bytesize > JvmTsHelpers::KOTLIN_EXPRESSION_SIZE
          value << part
        end
        value.to_s
      end
    end

    # Framework constants (for example Spring HttpHeaders) are only
    # known to the corresponding extractor.
    private def builtin_key(raw : String) : String?
      nil
    end

    private def handler_key(node, source, bindings : Bindings)
      keys = bindings.keys
      wire_value(node, source, keys.constants, keys.locals, bindings: bindings)
    end

    # Visit the initializer before exposing the new binding. In particular,
    # a destructuring declaration can read the collection it shadows.
    private def scan_handler_binding(node, ty, source, bindings : Bindings, &)
      name = binding_name(node, ty, source) if ty == "assignment"
      immutable = false
      origin = key = destructured = nil
      HandlerTS.each_named_arg(node) do |child|
        case HandlerTS.kotlin_node_type(child)
        when "binding_pattern_kind"
          immutable = HandlerTS.node_text(child, source) == "val"
        when "variable_declaration"
          if id = HandlerTS.first_named_arg(child)
            name = HandlerTS.node_text(id, source)
          end
        when "multi_variable_declaration"
          destructured = child
        else
          origin = yield child
          key = handler_key(child, source, bindings) if immutable && name && !origin
        end
      end
      if name
        bindings[name] = origin || key || :shadowed
      elsif destructured
        each_parameter_name(destructured, source) { |id| bindings[id] = :shadowed }
      end
    end

    # Only transfer a receiver through a direct, single-argument call
    # in the same statement list. Parameter names alone are not evidence.
    private def local_function_scope(node, source, outer : Bindings, &)
      params = nil
      HandlerTS.each_named_arg(node) do |child|
        params = child if HandlerTS.node_type?(child, "function_value_parameters")
      end
      single = params && HandlerTS.named_arg_count(params) == 1
      passed = nil
      used = find_local_reference(node, source, nil) do |hit|
        if single && (arg = direct_local_argument(node, hit))
          kind = yield arg
          if kind && kind != :shadowed
            passed = kind unless assignment_before_call?(node, hit)
            # A subsequent call would also cross this assignment.
            next true
          end
        end
        !single
      end
      return unless used
      nested = outer.dup
      if params
        HandlerTS.each_named_arg(params) do |param|
          next unless HandlerTS.node_type?(param, "parameter") && (name = HandlerTS.first_named_arg(param))
          nested[HandlerTS.node_text(name, source)] = passed || :shadowed
        end
      end
      nested
    end

    private def direct_local_argument(decl, reference)
      call = HandlerTS.parent(reference)
      return unless call && HandlerTS.node_type?(call, "call_expression")
      scope = HandlerTS.parent(decl)
      return unless scope
      # Wrapping a call in a return, initializer or another call does
      # not introduce a new binding. Never cross a nested lexical scope.
      statement = call
      while parent = HandlerTS.parent(statement)
        break if parent.id == scope.id
        return unless HandlerTS.kotlin_node_type(parent).in?("value_argument", "value_arguments", "call_suffix", "call_expression", "property_declaration", "parenthesized_expression", "jump_expression")
        statement = parent
      end
      return unless parent
      return if LibTreeSitter.ts_node_start_byte(statement) < LibTreeSitter.ts_node_end_byte(decl)
      HandlerTS.each_named_arg(call) do |suffix|
        next unless HandlerTS.node_type?(suffix, "call_suffix")
        HandlerTS.each_named_arg(suffix) do |args|
          next unless HandlerTS.node_type?(args, "value_arguments") && HandlerTS.named_arg_count(args) == 1
          if arg = HandlerTS.first_named_arg(args)
            return argument_expression(arg)
          end
        end
      end
      nil
    end

    private def argument_expression(arg : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      value = nil
      HandlerTS.each_named_arg(arg) { |child| value = child }
      value
    end

    # The binding table describes the declaration site. Check siblings
    # once for the first possible transfer and decline large scopes.
    private def assignment_before_call?(decl, reference)
      scope = HandlerTS.parent(decl)
      return true unless scope && LibTreeSitter.ts_node_named_child_count(scope) <= 256
      start = LibTreeSitter.ts_node_end_byte(decl)
      finish = LibTreeSitter.ts_node_start_byte(reference)
      HandlerTS.each_named_arg(scope) do |sibling|
        pos = LibTreeSitter.ts_node_start_byte(sibling)
        break if pos >= finish
        return true if pos >= start && HandlerTS.node_type?(sibling, "assignment")
      end
      false
    end

    private def unused_handler_lambda?(node, source)
      decl = HandlerTS.parent(node)
      return false unless decl && HandlerTS.node_type?(decl, "property_declaration")
      return false unless name = property_name(decl, source)
      !local_declaration_referenced?(decl, source, name.strip('`'))
    end

    private def binding_name(node : LibTreeSitter::TSNode, ty : String, source : String) : String?
      if ty == "property_declaration"
        return property_name(node, source)
      end
      return unless target = Noir::TreeSitter.first_named_child(node)
      return unless Noir::TreeSitter.kotlin_node_type(target) == "directly_assignable_expression"
      # Only a direct assignment to a name can replace its binding.
      return unless LibTreeSitter.ts_node_named_child_count(target) == 1
      return unless ident = Noir::TreeSitter.first_named_child(target)
      return unless Noir::TreeSitter.kotlin_node_type(ident) == "simple_identifier"
      LibTreeSitter.ts_node_child_count(node).times do |i|
        if Noir::TreeSitter.kotlin_node_type(LibTreeSitter.ts_node_child(node, i.to_u32)) == "="
          return Noir::TreeSitter.node_text(ident, source)
        end
      end
      nil
    end

    private def property_name(node : LibTreeSitter::TSNode, source : String) : String?
      Noir::TreeSitter.each_named_child(node) do |child|
        next unless Noir::TreeSitter.kotlin_node_type(child) == "variable_declaration"
        Noir::TreeSitter.each_named_child(child) do |sub|
          return Noir::TreeSitter.node_text(sub, source) if Noir::TreeSitter.kotlin_node_type(sub) == "simple_identifier"
        end
      end
      nil
    end

    private def each_parameter_name(params : LibTreeSitter::TSNode, source : String, &block : String ->)
      Noir::TreeSitter.each_named_child(params) do |param|
        case Noir::TreeSitter.kotlin_node_type(param)
        when "multi_variable_declaration"
          each_parameter_name(param, source, &block)
        when "variable_declaration"
          if ident = Noir::TreeSitter.first_named_arg(param)
            block.call(Noir::TreeSitter.node_text(ident, source))
          end
        end
      end
    end

    # Loop variables bind only in the body; the iterable still sees the
    # enclosing scope. A catch parameter binds only in its catch block.
    private def each_scope_binding(node : LibTreeSitter::TSNode, source : String, &block : String ->)
      catch_scope = Noir::TreeSitter.kotlin_node_type(node) == "catch_block"
      Noir::TreeSitter.each_named_arg(node) do |child|
        case Noir::TreeSitter.kotlin_node_type(child)
        when "simple_identifier"
          block.call(Noir::TreeSitter.node_text(child, source)) if catch_scope
        when "variable_declaration"
          if ident = Noir::TreeSitter.first_named_arg(child)
            block.call(Noir::TreeSitter.node_text(ident, source))
          end
        when "multi_variable_declaration"
          each_parameter_name(child, source, &block)
        end
      end
    end

    # A declaration alone does not execute its body. Retain referenced local
    # callables conservatively, including callable references and constructors.
    # Unknown operator dispatch and exhausted lookup budgets keep the previous
    # body scan instead of hiding a possible input.
    private def local_declaration_referenced?(decl : LibTreeSitter::TSNode, source : String, name : String? = nil) : Bool
      find_local_reference(decl, source, name) { true }
    end

    private def find_local_reference(decl, source, name, &) : Bool
      root = LibTreeSitter.ts_tree_root_node(decl.tree.as(LibTreeSitter::TSTree))
      recovered = LibTreeSitter.ts_node_has_error(root)
      Noir::TreeSitter.each_named_arg(decl) do |child|
        case Noir::TreeSitter.kotlin_node_type(child)
        when "simple_identifier", "type_identifier"
          name ||= Noir::TreeSitter.node_text(child, source).strip('`')
        when "modifiers"
          text = Noir::TreeSitter.node_text(child, source)
          return true if text.includes?("operator") || text.includes?("infix")
        end
      end
      return true unless target = name
      return true if target.empty?

      scope = decl
      in_type = false
      while parent = Noir::TreeSitter.parent(scope)
        type = Noir::TreeSitter.kotlin_node_type(parent)
        break if type == "function_declaration"
        in_type ||= type.in?("class_body", "class_declaration", "object_declaration", "object_literal")
        scope = parent
        break if type == "lambda_literal" && !in_type
      end
      # Recovery can place an invocation outside a truncated lambda span.
      scope = root if recovered
      local_reference_in?(scope, decl, source, target) { |hit| yield hit }
    end

    private def local_reference_in?(scope : LibTreeSitter::TSNode, decl : LibTreeSitter::TSNode, source : String, name : String, &) : Bool
      scope_start = LibTreeSitter.ts_node_start_byte(scope).to_i
      finish = LibTreeSitter.ts_node_end_byte(scope).to_i
      return true if finish - scope_start > 64 * 1024
      # String#byte_index searches to the end of its receiver. Limit the
      # searched bytes too, so a small handler cannot scan the whole file.
      scoped_source = source.byte_slice(scope_start, finish - scope_start)
      offset = 0
      decl_start = LibTreeSitter.ts_node_start_byte(decl).to_i
      decl_end = LibTreeSitter.ts_node_end_byte(decl).to_i
      matched = false
      remaining = 1024
      # Search only name hits, then ask the tree whether each hit is an
      # identifier. Comments and literal text cannot activate a declaration.
      while relative = scoped_source.byte_index(name, offset)
        offset = relative + name.bytesize
        found = scope_start + relative
        next if decl_start <= found < decl_end
        remaining -= 1
        return true if remaining < 0
        node = LibTreeSitter.ts_node_named_descendant_for_byte_range(scope, found.to_u32, (scope_start + offset).to_u32)
        next if LibTreeSitter.ts_node_is_null(node)
        type = Noir::TreeSitter.kotlin_node_type(node)
        if type == "simple_identifier" || type == "type_identifier"
          if Noir::TreeSitter.node_text(node, source).strip('`') == name
            matched = true
            return true if yield node
          end
        end
        return true if type == "ERROR" || LibTreeSitter.ts_node_has_error(node)
      end
      matched
    end
  end
end
