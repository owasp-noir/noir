require "./kotlin_handler_bindings"

module Noir::TreeSitterKotlinParameterExtractor
  include Noir::KotlinHandlerBindings
  extend Noir::JvmTsHelpers::KotlinNavigation

  private alias TS = Noir::TreeSitter
  private alias Node = LibTreeSitter::TSNode

  # Most handlers have one receiver. Allocate the hash only for a second
  # receiver or a local alias. Nested scopes must own their additional names.
  private class Bindings
    property receiver : Symbol?
    @name : String?
    # A symbol denotes a request source, a string is an immutable key,
    # and a nil entry masks an outer constant or receiver.
    alias Value = (Symbol | String)?
    @value : Value
    protected setter others : Hash(String, Value)?

    def empty?
      @name.nil?
    end

    def lookup(name : String) : Value
      name == @name ? @value : @others.try(&.[name]?)
    end

    def []?(name : String) : Symbol?
      lookup(name).as?(Symbol)
    end

    def has_key?(name : String)
      name == @name || @others.try(&.has_key?(name))
    end

    def []=(name : String, value : Value)
      if @name.nil? || name == @name
        @name = name
        @value = value
      else
        (@others ||= Hash(String, Value).new)[name] = value
      end
    end

    def hide(name : String, mask : Bool)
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

  # All request arguments share one walk. Each handler owns its binding
  # table, so request names never become keys in a process-wide cache.
  private record ReadContext, source : String, params : Array(Param),
    constants : Hash(String, String), locals : Hash(String, String),
    bodies : Array(String)? = nil

  private def scan_request_body(method : Node, bindings : Bindings, context : ReadContext)
    TS.each_named_arg(method) do |child|
      case TS.kotlin_node_type(child)
      when "function_value_parameters"
        # A single parameter is the request that triggered this walk.
        next if LibTreeSitter.ts_node_named_child_count(child) == 1
        TS.each_named_arg(child) do |param|
          next unless TS.node_type?(param, "parameter") && (id = TS.first_named_arg(param))
          name = TS.node_text(id, context.source)
          unbind(bindings, name, context) unless bindings.has_key?(name)
        end
      when "function_body"
        read_expression(child, bindings, context, 0)
        break
      end
    end
  end

  # A parameter or local can hide the owner of a qualified constant too.
  private def unbind(bindings, name, ctx)
    bindings.hide(name, !bindings.receiver.nil? || !ctx.locals.empty? || !ctx.constants.empty? || name.in?("HttpHeaders", "org", "parameterMap"))
  end

  # The result describes the value of the expression, not its children.
  # For example r.headers() returns a header receiver, while r.header("X")
  # consumes a key and returns an ordinary value.
  private def read_expression(node : Node, bindings : Bindings, ctx : ReadContext, depth : Int32) : Symbol?
    return if depth > TS::MAX_AST_DEPTH
    source = ctx.source
    kind = TS.kotlin_node_type(node)
    case kind
    when "simple_identifier"
      name = TS.node_text(node, source)
      return parameter_map(bindings.receiver) if name == "parameterMap" && !bindings.has_key?(name)
      return bindings[name]?
    when "this_expression"
      return bindings.receiver if TS.node_text(node, source) == "this"
      return
    when "parenthesized_expression", "postfix_expression"
      if inner = TS.first_named_arg(node)
        return read_expression(inner, bindings, ctx, depth + 1)
      end
      return
    when "user_type", "type_arguments", "variable_declaration", "lambda_parameters", "string_content"
      return
    when "string_literal"
      TS.each_named_arg(node) do |child|
        read_expression(child, bindings, ctx, depth + 1) if TS.node_type?(child, "interpolated_expression")
      end
      return
    when "property_declaration", "assignment"
      name = binding_name(node, kind, source)
      immutable = false
      value = nil
      TS.each_named_arg(node) do |child|
        if TS.node_type?(child, "binding_pattern_kind")
          immutable = TS.node_text(child, source) == "val"
          next
        end
        next if TS.node_type?(child, "variable_declaration")
        if name && kind == "property_declaration" && TS.node_type?(child, "lambda_literal")
          next unless local_declaration_referenced?(node, source, name.strip('`'))
        end
        value = read_expression(child, bindings, ctx, depth + 1)
        if name && immutable && !value
          value = wire_value(child, source, ctx.constants, ctx.locals, bindings: bindings)
        end
      end
      if name
        value ? (bindings[name] = value) : unbind(bindings, name, ctx)
      elsif kind == "property_declaration"
        TS.each_named_arg(node) do |child|
          each_parameter_name(child, source) { |id| unbind(bindings, id, ctx) } if TS.node_type?(child, "multi_variable_declaration")
        end
      end
      return
    when "navigation_expression"
      receiver = TS.first_named_arg(node)
      return unless receiver
      origin = read_expression(receiver, bindings, ctx, depth + 1)
      return parameter_map(origin) if origin && last_navigation_segment(node, source) == "parameterMap"
      return
    when "call_expression"
      return read_call(node, bindings, ctx, depth)
    when "indexing_expression"
      receiver = TS.first_named_arg(node)
      return unless receiver
      origin = read_expression(receiver, bindings, ctx, depth + 1)
      TS.each_named_arg(node) do |suffix|
        next unless TS.node_type?(suffix, "indexing_suffix")
        if origin && origin.in?(:query, :form, :header, :cookie) && TS.named_arg_count(suffix) == 1
          if key = TS.first_named_arg(suffix)
            next if emit_key(key, origin.to_s, ctx, bindings)
          end
        end
        read_expression(suffix, bindings, ctx, depth + 1)
      end
      return
    when "lambda_literal"
      read_lambda(node, bindings, ctx, depth, nil, false)
      return
    when "function_declaration", "class_declaration", "object_declaration"
      return unless local_declaration_referenced?(node, source)
      bindings = bindings.dup
      bindings.receiver = nil unless kind == "function_declaration"
      if kind == "function_declaration" && (arguments = function_value_parameters(node))
        TS.each_named_arg(arguments) do |argument|
          next unless TS.node_type?(argument, "parameter")
          if id = TS.first_named_arg(argument)
            unbind(bindings, TS.node_text(id, source), ctx)
          end
        end
      end
    when "for_statement"
      TS.each_named_arg(node) do |child|
        scope = bindings
        if TS.node_type?(child, "control_structure_body")
          scope = bindings.dup
          each_scope_binding(node, source) { |id| unbind(scope, id, ctx) }
        end
        read_expression(child, scope, ctx, depth + 1)
      end
      return
    when "catch_block"
      bindings = bindings.dup
      each_scope_binding(node, source) { |id| unbind(bindings, id, ctx) }
    when "control_structure_body", "object_literal", "try_expression", "finally_block"
      bindings = bindings.dup
      bindings.receiver = nil if kind == "object_literal"
    end
    TS.each_named_arg(node) { |child| read_expression(child, bindings, ctx, depth + 1) }
    nil
  end

  private def parameter_map(origin)
    case origin
    when :servlet_form  then :form
    when :servlet_query then :query
    end
  end

  private def read_lambda(node, bindings, ctx, depth, origin, capture, receiver = bindings.receiver)
    nested = bindings.dup
    nested.receiver = receiver
    params = TS.first_named_arg(node)
    if params && TS.node_type?(params, "lambda_parameters")
      each_parameter_name(params, ctx.source) do |id|
        if origin && id != "_"
          nested[id] = origin
        else
          unbind(nested, id, ctx)
        end
      end
    elsif origin
      nested["it"] = origin
    elsif !capture
      unbind(nested, "it", ctx)
    end
    TS.each_named_arg(node) { |child| read_expression(child, nested, ctx, depth + 1) }
  end

  RECEIVER_SCOPES = {"with", "run", "runCatching", "apply"}
  ARGUMENT_SCOPES = {"let", "also", "takeIf", "takeUnless"}

  private def call_parts(node)
    args = types = trailing = nil
    TS.each_named_child(node) do |suffix|
      next unless TS.node_type?(suffix, "call_suffix")
      TS.each_named_child(suffix) do |part|
        case TS.kotlin_node_type(part)
        when "value_arguments"  then args = part
        when "type_arguments"   then types = part
        when "annotated_lambda" then trailing = part
        end
      end
    end
    {args, types, trailing}
  end

  private def read_call(node : Node, bindings : Bindings, ctx : ReadContext, depth : Int32) : Symbol?
    callee = TS.first_named_arg(node)
    return unless callee
    args, types, trailing = call_parts(node)
    # with(r) { ... } and map.getOrElse(key) { ... } are nested calls
    # in the grammar. Keep a previous lambda call as a separate expression.
    if trailing && TS.node_type?(callee, "call_expression")
      inner_args, inner_types, inner_block = call_parts(callee)
      if inner_args && !inner_block && (target = TS.first_named_arg(callee))
        args, types, callee = inner_args, inner_types, target
      end
    end

    origin = nil
    name = ""
    case TS.kotlin_node_type(callee)
    when "navigation_expression"
      if receiver = TS.first_named_arg(callee)
        origin = read_expression(receiver, bindings, ctx, depth + 1)
      end
      if origin || trailing || bindings.receiver
        name = last_navigation_segment(callee, ctx.source)
        name = "" if name == "with" && TS.node_text(callee, ctx.source) != "kotlin.with"
      elsif receiver && TS.node_type?(receiver, "simple_identifier") && TS.node_text(callee, ctx.source) == "kotlin.with"
        name = "with"
      end
    when "simple_identifier"
      origin = bindings.receiver
      name = TS.node_text(callee, ctx.source)
      if bindings.has_key?(name)
        origin = nil
        name = ""
      end
    else
      read_expression(callee, bindings, ctx, depth + 1)
    end

    block = nil
    if trailing
      TS.each_named_arg(trailing) do |part|
        block = part if TS.node_type?(part, "lambda_literal")
      end
    end
    if args
      if origin
        result = read_accessor(origin, name, args, types, ctx, bindings)
        return if result == :static_key && !block
      end
      unless result == :static_key
        # Kotlin permits the block inside parentheses as well. Evaluate
        # the with receiver once and visit defaults and dynamic keys too.
        scope_call = RECEIVER_SCOPES.includes?(name) || ARGUMENT_SCOPES.includes?(name) || name == "getOrElse"
        TS.each_named_arg(args) do |arg|
          if scope_call && (value = classify_value_argument(arg, ctx.source)[2])
            if !trailing && TS.node_type?(value, "lambda_literal")
              block = value
              next
            elsif name == "with"
              origin = read_expression(value, bindings, ctx, depth + 1)
              next
            end
          end
          read_expression(arg, bindings, ctx, depth + 1)
        end
      end
    end
    return result unless block
    alias_kind = origin if ARGUMENT_SCOPES.includes?(name)
    receiver_scope = RECEIVER_SCOPES.includes?(name)
    scope = receiver_scope ? origin : bindings.receiver
    read_lambda(block, bindings, ctx, depth + 1, alias_kind, receiver_scope || name == "getOrElse", scope)
    origin if name.in?("apply", "also", "takeIf", "takeUnless")
  end

  private def read_accessor(origin, name, args, types, ctx, bindings) : Symbol?
    count = 0
    arg = nil
    TS.each_named_arg(args) do |child|
      arg ||= child
      count += 1
      break if count > 2
    end
    if count == 0
      case origin
      when :server
        case name
        when "headers"               then return :server_headers
        when "cookies"               then return :cookie
        when "params", "queryParams" then return :query
        end
      when :server_headers
        return :header if name == "asHttpHeaders"
      when :servlet_query, :servlet_form
        return origin == :servlet_form ? :form : :query if name == "getParameterMap"
      end
    end
    if origin == :server && name.in?("awaitBody", "awaitBodyOrNull", "bodyToMono", "bodyToFlux", "bodyToFlow", "body")
      read_body_type(types, args, ctx)
      return
    end
    return unless count == (name == "getOrDefault" ? 2 : 1) || (name == "getOrElse" && count == 2)
    location = case origin
               when :query, :form, :header, :cookie
                 origin.to_s if MAP_ACCESSORS.includes?(name)
               when :servlet_query, :servlet_form
                 case name
                 when "getParameter", "getParameterValues"                       then origin == :servlet_form ? "form" : "query"
                 when "getHeader", "getHeaders", "getIntHeader", "getDateHeader" then "header"
                 when "getPart", "getFile", "getFiles"                           then "form"
                 end
               when :server
                 case name
                 when "queryParam", "param" then "query"
                 when "header"              then "header"
                 end
               when :server_headers
                 "header" if name.in?("firstHeader", "header")
               end
    return unless location && arg
    _, _, key = classify_value_argument(arg, ctx.source)
    # Only a single resolved argument can skip the nested-expression walk.
    return :static_key if key && emit_key(key, location, ctx, bindings) && count == 1
    nil
  end

  private def emit_key(key : Node, location : String, ctx : ReadContext, bindings : Bindings)
    name = wire_value(key, ctx.source, ctx.constants, ctx.locals, bindings: bindings)
    return if !name || name.empty?
    unless input_bound?(ctx.params, name, location)
      ctx.params << Param.new(name, "", location)
    end
    true
  end

  # Restrict the text check to the type argument or class token of a
  # verified request call. A response or downstream client cannot match.
  private def read_body_type(types, args, ctx)
    return unless bodies = ctx.bodies
    if types
      return unless TS.named_arg_count(types) == 1 && (projection = TS.first_named_arg(types))
      token = TS.node_text(projection, ctx.source)
      match = token.match(/\A([\w.]+)\??\z/)
    elsif arg = TS.first_named_arg(args)
      token = TS.node_text(arg, ctx.source)
      match = token.match(/\A([\w.]+)\s*::\s*class(?:\s*\.\s*java)?\z/)
    end
    add_type_name(bodies, match[1]) if match
  end
end
