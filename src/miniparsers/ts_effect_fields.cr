module Noir::TSContractExtractor
  # Effect selects and overwrites fields by their decoded names. Report
  # only the encoded names at the boundary. A nil value masks an earlier
  # field even when the winning wire name is dynamic.
  private alias EffectShape = Hash(String, String?)

  # A derived struct can visit a declaration, a constructor, its object
  # and a .fields reference per layer, plus the outer request.
  private MAX_EFFECT_SHAPE_DEPTH = 4 * (MAX_ALIAS_DEPTH + 1)

  # Constructors require a Schema binding. Instance operations such
  # as .pick and .pipe are validated by following the receiver instead.
  private def effect_schema_property(call, ctx) : String?
    prop = call_property(call, ctx) || return effect_operation(call, "Schema", ctx)
    return prop unless prop.in?("Struct", "Union", "TaggedStruct", "extend", "fromKey")
    mod = receiver(call, ctx) || return
    prop if effect_module?(mod, "Schema", ctx)
  end

  private def effect_shape(node : LibTreeSitter::TSNode, ctx : Context, depth : Int32) : EffectShape?
    return unless ctx.visit_schema?(depth, MAX_EFFECT_SHAPE_DEPTH)
    bindings = ctx.effect_bindings || return
    node = ctx.grammar.unwrap(node)
    case ctx.grammar.type(node)
    when "identifier", "shorthand_property_identifier"
      name = text(node, ctx)
      decl = ctx.visible_decl(node, name) || return
      return unless ctx.constants.includes?(name) || ctx.grammar.type(decl).in?("class_declaration", "abstract_class_declaration")
      # Each projection can mutate its own copy. A cycle or cutoff
      # must not poison a later, shallower read of the same declaration.
      if cached = bindings.shapes[decl.id]?
        return cached.dup
      end
      unless ctx.active_schemas.add?(decl.id)
        ctx.schema_cutoffs += 1
        return
      end
      cutoffs = ctx.schema_cutoffs
      begin
        shape = effect_shape(decl, ctx, depth + 1) || return
        bindings.shapes[decl.id] = shape.dup if cutoffs == ctx.schema_cutoffs
        return shape
      ensure
        ctx.active_schemas.delete(decl.id)
      end
    when "class_declaration", "abstract_class_declaration"
      parent = superclass_value(node) || return
      return effect_shape(parent, ctx, depth + 1)
    when "object"
      shape = EffectShape.new
      each_property(node, ctx, keys_only: !bindings.from_key?) do |key, value|
        if key
          shape[key] = bindings.from_key? ? effect_wire_name(key, value, ctx) : key
        elsif source = static_value(value, ctx)
          # Spreading a schema itself does not spread its field map.
          next unless ctx.grammar.type(source).in?("object", "member_expression")
          effect_shape(value, ctx, depth + 1).try { |spread| shape.merge!(spread) }
        end
      end
      return shape
    when "member_expression"
      prop = TreeSitter.field(node, ctx.grammar.property_id) || return
      return unless text(prop, ctx) == "fields"
      source = TreeSitter.field(node, ctx.grammar.object_id) || return
      return effect_struct_shape(source, ctx, depth)
    when "call_expression"
      return effect_call_shape(node, ctx, depth, effect_schema_property(node, ctx))
    end
    nil
  end

  # A plain field map does not itself own schema methods or .fields.
  private def effect_struct_shape(source, ctx, depth) : EffectShape?
    return if static_value(source, ctx).try { |value| ctx.grammar.type(value) == "object" }
    effect_shape(source, ctx, depth + 1)
  end

  private def effect_call_shape(call, ctx, depth, prop) : EffectShape?
    arg = first_arg(call, ctx)
    case prop
    when "Struct"
      return unless arg
      effect_shape(arg, ctx, depth + 1)
    when "TaggedStruct"
      effect_tagged_shape(call, prop, ctx, depth)
    when "extend"
      return unless arg
      other = second_arg(call, ctx) || return
      fields = effect_shape(arg, ctx, depth + 1) || EffectShape.new
      effect_shape(other, ctx, depth + 1).try { |extra| fields.merge!(extra) }
      fields
    when "pipe", "pick", "omit", "mapFields", "annotations", "annotate"
      source = receiver(call, ctx) || return
      fields = effect_struct_shape(source, ctx, depth) || return
      if prop == "pipe"
        each_arg(call, ctx) { |step| effect_transform!(fields, step, ctx, depth) }
      elsif prop == "mapFields" && arg
        if selector = static_value(arg, ctx)
          op = effect_operation(selector, "Struct", ctx)
          effect_select!(fields, selector, op, ctx, tuple: true) if op.in?("pick", "omit")
        end
      elsif prop.in?("pick", "omit")
        effect_select!(fields, call, prop, ctx)
      end
      fields
    else
      factory = TreeSitter.field(call, ctx.grammar.function_id) || return
      if call_property(factory, ctx) == "extend" && arg
        parent = receiver(factory, ctx) || return
        fields = effect_struct_shape(parent, ctx, depth) || return
        effect_shape(arg, ctx, depth + 1).try { |extra| fields.merge!(extra) }
        return fields
      end
      kind = effect_operation(factory, "Schema", ctx) || return
      return unless SCHEMA_CLASS_CALLS.includes?(kind)
      return arg.try { |value| effect_shape(value, ctx, depth + 1) } if kind == "Class"
      effect_tagged_shape(call, kind, ctx, depth)
    end
  end

  private def effect_transform!(fields, step, ctx, depth)
    step = static_value(step, ctx) || return
    case operation = effect_operation(step, "Schema", ctx)
    when "pick", "omit"
      effect_select!(fields, step, operation, ctx)
    when "extend", "fieldsAssign"
      extra = first_arg(step, ctx) || return
      effect_shape(extra, ctx, depth + 1).try { |added| fields.merge!(added) }
    when "encodeKeys"
      map = first_arg(step, ctx).try { |value| object_node(value, ctx) } || return fields.clear
      each_pair(map, ctx) do |key, value|
        fields[key] = string_value(value, ctx) if fields.has_key?(key)
      end
    end
  end

  private def effect_tagged_shape(call, kind, ctx, depth)
    value = second_arg(call, ctx) || return
    if kind == "TaggedRequest"
      options = object_node(value, ctx) || return
      value = properties(options, ctx)["payload"]? || return
    end
    fields = EffectShape{"_tag" => "_tag"}
    effect_shape(value, ctx, depth + 1).try { |extra| fields.merge!(extra) }
    fields
  end

  private def effect_select!(fields, call, operation, ctx, *, tuple = false)
    keys = Set(String).new
    each_arg(call, ctx) do |arg|
      if tuple || ctx.grammar.type(arg) == "spread_element"
        expr = tuple ? arg : TreeSitter.first_named_arg(arg)
        items = expr.try { |value| static_value(value, ctx) } || next
        next unless ctx.grammar.type(items) == "array"
        TreeSitter.each_named_arg(items) { |item| string_value(item, ctx).try { |key| keys << key } }
      else
        string_value(arg, ctx).try { |key| keys << key }
      end
    end
    fields.select! { |key, _| keys.includes?(key) == (operation == "pick") }
  end

  private def effect_wire_name(key, value, ctx, depth = 0) : String?
    return key if depth >= MAX_ALIAS_DEPTH
    field = static_value(value, ctx) || return key
    case effect_schema_property(field, ctx)
    when "fromKey"
      return second_arg(field, ctx).try { |arg| string_value(arg, ctx) }
    when "pipe"
      if source = receiver(field, ctx)
        key = effect_wire_name(key, source, ctx, depth + 1)
      end
      each_arg(field, ctx) do |step|
        transform = static_value(step, ctx) || next
        next unless effect_operation(transform, "Schema", ctx) == "fromKey"
        key = first_arg(transform, ctx).try { |arg| string_value(arg, ctx) }
      end
    end
    key
  end
end
