module Noir::TSContractExtractor
  # Effect setters replace their own schema. Keep payload and URL params
  # separate until the endpoint is mounted, even on GET where both will
  # eventually contribute query parameters.
  private class EffectRoute < Route
    @inputs : Array(Tuple(String, Array(String)))?

    def set_input(kind : String, fields : Array(String))
      inputs = @inputs ||= Array(Tuple(String, Array(String))).new(2)
      inputs.reject! { |previous, _| previous == kind }
      inputs << {kind, fields}
    end

    def mounted(prefix)
      copy = EffectRoute.new(method, TSContractExtractor.effect_prefix(prefix, path), line)
      copy.params.concat(params)
      @inputs.try &.each { |kind, fields| copy.set_input(kind, fields) }
      copy
    end

    def finish
      @inputs.try &.each { |kind, fields| add_fields(fields, location(kind)) }
      @inputs = nil
    end

    private def location(kind)
      return kind unless kind.in?("payload", "form")
      return "query" if method.in?("GET", "HEAD", "OPTIONS", "TRACE")
      kind == "form" ? "form" : "json"
    end
  end

  # The ordinary and curried factories both accept (name, path, options).
  # Parse the options only when present, including on direct .add arguments.
  private def effect_route(call, endpoint, ctx) : EffectRoute?
    args = TreeSitter.field(call, ctx.grammar.arguments_id) || return
    path = nth_arg(args, 1, ctx).try { |arg| string_value(arg, ctx) } || return
    route = EffectRoute.new(endpoint[0], path, endpoint[1])
    return route if LibTreeSitter.ts_node_named_child_count(args) < 3
    options = nth_arg(args, 2, ctx).try { |arg| object_node(arg, ctx) } || return route
    # Resolve spread overrides before reading schemas. Path parameters
    # come from the URL and response schemas never describe request data.
    properties(options, ctx).each do |key, value|
      case key
      when "query"   then route.set_input("query", effect_input_fields(value, ctx))
      when "headers" then route.set_input("header", effect_input_fields(value, ctx))
      when "payload" then effect_payload(route, value, ctx)
      end
    end
    route
  end

  private def effect_payload(route, value, ctx)
    payload = static_value(value, ctx)
    if payload && ctx.grammar.type(payload) == "array"
      # A v4 endpoint may accept several content types at the same path.
      formats = {} of String => Array(String)
      TreeSitter.each_named_arg(payload) do |schema|
        kind = effect_encoding(schema, ctx)
        (formats[kind] ||= [] of String).concat(schema_fields(schema, ctx))
      end
      formats.each { |kind, fields| route.set_input(kind, fields) }
    else
      route.set_input(effect_encoding(value, ctx), effect_input_fields(value, ctx))
    end
  end

  private def effect_encoding(value, ctx)
    schema = static_value(value, ctx) || return "payload"
    # Plain field maps are wrapped as form-encoded structs by Effect 4.
    return "form" if ctx.grammar.type(schema) == "object"
    if ctx.grammar.type(schema) == "member_expression"
      prop = TreeSitter.field(schema, ctx.grammar.property_id)
      return "form" if prop && text(prop, ctx) == "fields"
    end
    # The last encoding wins. A later pipe may add metadata only,
    # in which case the previous encoding remains in force.
    MAX_ALIAS_DEPTH.times do
      break unless call_property(schema, ctx) == "pipe"
      kind = nil
      each_arg(schema, ctx) do |step|
        transform = static_value(step, ctx) || next
        case effect_operation(transform, "HttpApiSchema", ctx)
        when "asFormUrlEncoded", "asMultipart", "asMultipartStream" then kind = "form"
        when "asJson"                                               then kind = "payload"
        end
      end
      return kind if kind
      source = receiver(schema, ctx) || break
      schema = static_value(source, ctx) || break
    end
    "payload"
  end
end
