module Noir::TreeSitterJavaParameterExtractor
  # Each walk follows one input through its local aliases. No AST nodes
  # or variable names survive the handler that supplied the input.
  private class RequestReads
    alias Node = LibTreeSitter::TSNode

    # :other also masks a same-named class constant. Local declarations
    # expire at block exit, but writes to enclosing names remain visible.
    @bindings = {} of String => Symbol
    @locals = [] of String
    @keys = {} of String => String

    # A shallower visit can still reach helpers beyond a deeper visit.
    private alias Helper = {UInt32, String, Symbol, Int32}
    @owner_body : Node?

    def initialize(@source : String, @constants : Hash(String, String), @owner : String,
                   @index : FileIndex, @format : String, @sink : Array(Param), @depth : Int32 = 0, @visited : Set(Helper)? = nil)
    end

    def scan(method : Node, name : String, kind : Symbol) : Nil
      return unless body = TreeSitter.field(method, "body")
      if params = TreeSitter.field(method, "parameters")
        TreeSitter.each_named_child(params) do |param|
          if id = TreeSitter.field(param, "name")
            @bindings[TreeSitter.node_text(id, @source)] = :other
          end
        end
      end
      @owner_body = TreeSitter.parent(method)
      @bindings[name] = kind
      visit(body)
    end

    private def visit(node : Node) : Nil
      case TreeSitter.java_node_type(node)
      when "class_body", "class_declaration", "record_declaration", "enum_declaration"
        return
      when "string_literal", "identifier", "character_literal", "line_comment", "block_comment", "type_arguments", "modifiers"
        return
      when "block", "for_statement", "enhanced_for_statement", "try_with_resources_statement", "lambda_expression"
        mark = @locals.size
        TreeSitter.each_named_child(node) { |child| visit(child) }
        while @locals.size > mark
          name = @locals.pop
          @bindings.delete(name)
          @keys.delete(name)
        end
        return
      when "variable_declarator"
        declare(node)
      when "assignment_expression"
        # The previous binding is still visible on the right of an assignment.
        TreeSitter.each_named_child(node) { |child| visit(child) }
        reassign(node)
        return
      when "method_invocation"
        read(node)
      end
      TreeSitter.each_named_child(node) { |child| visit(child) }
    end

    private def declare(node : Node) : Nil
      id = TreeSitter.field(node, "name") || return
      name = TreeSitter.node_text(id, @source)
      @locals << name
      value = TreeSitter.field(node, "value")
      if value && @format == "json" && (kind = parsed_body(node, value))
        @bindings[name] = kind
      else
        bind(name, value)
      end
    end

    private def reassign(node : Node) : Nil
      left = TreeSitter.field(node, "left") || return
      left = TreeSitter.unwrap_expression(left) if TreeSitter.node_type?(left, "parenthesized_expression")
      return unless TreeSitter.node_type?(left, "identifier")
      name = TreeSitter.node_text(left, @source)
      return unless @bindings.has_key?(name)
      operator = TreeSitter.field(node, "operator")
      value = TreeSitter.field(node, "right") if operator && TreeSitter.node_type?(operator, "=")
      bind(name, value)
    end

    private def bind(name : String, value : Node?) : Nil
      binding = value.try { |expr| origin(expr) }
      key = key_value(value, @format) if value && !binding && !TreeSitter.node_type?(value, "method_invocation")
      # Bound repeated local concatenation, e.g. key = key + key.
      if key && key.bytesize <= UInt16::MAX
        @keys[name] = key
      else
        @keys.delete(name)
      end
      @bindings[name] = binding || :other
    end

    private def origin(receiver : Node) : Symbol?
      receiver = TreeSitter.unwrap_expression(receiver) if TreeSitter.node_type?(receiver, "parenthesized_expression")
      return parameter_map(receiver) unless TreeSitter.node_type?(receiver, "identifier")
      kind = @bindings[TreeSitter.node_text(receiver, @source)]?
      kind unless kind == :other
    end

    private def parsed_body(declaration : Node, value : Node) : Symbol?
      value = TreeSitter.unwrap_expression(value) if TreeSitter.node_type?(value, "parenthesized_expression")
      if TreeSitter.node_type?(value, "cast_expression")
        value = TreeSitter.field(value, "value") || return
      end
      return unless TreeSitter.node_type?(value, "method_invocation")
      name = TreeSitter.field(value, "name") || return
      receiver = TreeSitter.field(value, "object") || return
      args = TreeSitter.field(value, "arguments") || return
      input = TreeSitter.first_named_arg(args) || return
      return unless origin(input) == :raw
      case TreeSitter.node_text(name, @source)
      when "parse"
        return unless TreeSitter.node_type?(receiver, "object_creation_expression")
        parser = TreeSitter.field(receiver, "type") || return
        return :map if {"JSONParser", "org.json.simple.parser.JSONParser"}.includes?(TreeSitter.node_text(parser, @source))
        return
      when "readTree"
        return unless TreeSitter.node_type?(receiver, "identifier")
      else
        return
      end
      parent = TreeSitter.parent(declaration) || return
      type = TreeSitter.field(parent, "type") || return
      :tree if {"JsonNode", "com.fasterxml.jackson.databind.JsonNode"}.includes?(TreeSitter.node_text(type, @source))
    end

    private def parameter_map(receiver : Node) : Symbol?
      return unless TreeSitter.node_type?(receiver, "method_invocation")
      name = TreeSitter.field(receiver, "name") || return
      return unless TreeSitter.node_text(name, @source) == "getParameterMap"
      request = TreeSitter.field(receiver, "object") || return
      request = TreeSitter.unwrap_expression(request) if TreeSitter.node_type?(request, "parenthesized_expression")
      return unless TreeSitter.node_type?(request, "identifier")
      :map if @bindings[TreeSitter.node_text(request, @source)]? == :request
    end

    private def key_value(key : Node, format : String) : String?
      JavaStringLiteral.resolve(key, @source) do |name|
        next @keys[name]? if @bindings.has_key?(name)
        name = name.lchop("org.springframework.http.") if name.starts_with?("org.springframework.http.HttpHeaders.")
        if format == "header" && name.starts_with?("HttpHeaders.")
          next TreeSitterJavaParameterExtractor.normalise_http_header_constant(name)
        end
        @constants["#{@owner}.#{name}"]? || (@constants[name]? if name.includes?('.'))
      end
    end

    # Resolve only unqualified or this-qualified calls to one method of
    # the same arity in this class. Never guess between overloads.
    private def forward(node : Node) : Nil
      name = TreeSitter.field(node, "name") || return
      candidates = @index.methods["#{@owner}##{TreeSitter.node_text(name, @source)}"]? || return
      args = TreeSitter.field(node, "arguments") || return
      arity = TreeSitter.named_arg_count(args)
      helper = nil
      candidates.each do |candidate|
        next unless TreeSitter.parent(candidate).try(&.id) == @owner_body.try(&.id)
        params = TreeSitter.field(candidate, "parameters") || next
        next unless TreeSitter.named_arg_count(params) == arity
        return if helper
        helper = candidate
      end
      return unless helper
      params = TreeSitter.field(helper, "parameters") || return
      formals = Array(Node).new(arity)
      TreeSitter.each_named_arg(params) { |fp| formals << fp }
      position = -1
      TreeSitter.each_named_arg(args) do |arg|
        position += 1
        kind = origin(arg)
        next unless kind
        fp = formals[position]? || next
        next unless TreeSitter.node_type?(fp, "formal_parameter")
        id = TreeSitter.field(fp, "name") || next
        local = TreeSitter.node_text(id, @source)
        visited = @visited ||= Set(Helper).new
        next unless visited.add?({LibTreeSitter.ts_node_start_byte(helper), local, kind, @depth})
        RequestReads.new(@source, @constants, @owner, @index, @format, @sink, @depth + 1, visited).scan(helper, local, kind)
      end
    end

    private def read(node : Node) : Nil
      receiver = TreeSitter.field(node, "object")
      receiver = TreeSitter.unwrap_expression(receiver) if receiver && TreeSitter.node_type?(receiver, "parenthesized_expression")
      if receiver.nil? || TreeSitter.node_type?(receiver, "this")
        forward(node) if @depth < 2
        return
      end
      kind = origin(receiver) || return
      name = TreeSitter.field(node, "name") || return
      accessor = TreeSitter.node_text(name, @source)
      format = case kind
               when :request
                 case accessor
                 when "getPart"                                                  then "form"
                 when "getParameter", "getParameterValues"                       then @format
                 when "getHeader", "getHeaders", "getIntHeader", "getDateHeader" then "header"
                 end
               when :tree
                 "json" if {"get", "path", "has", "hasNonNull"}.includes?(accessor)
               when :map
                 @format if MAP_ACCESSORS.includes?(accessor)
               end
      return unless format
      args = TreeSitter.field(node, "arguments") || return
      key = TreeSitter.first_named_arg(args) || return
      value = key_value(key, format)
      @sink << Param.new(value, "", format) if value && !value.empty?
    end
  end
end
