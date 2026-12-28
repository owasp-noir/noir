# Evaluate a small subset of Rocket route factories at each mount. Never
# cache syntax nodes or argument values across calls to the same factory.
module Analyzer::Rust::GeneratedRoutes
  private alias TS = Noir::TreeSitter
  private alias Node = LibTreeSitter::TSNode
  private alias Values = Hash(String, String)
  private record Factory, path : String, source : String, root : Node, prefix : String,
    imports : Noir::RustUseImports::Imports, regions : Array(Tuple(Int32, Int32))

  private def route_constructor_args(call, source, imports)
    constructor = call_function_text(call, source) || return
    owner, _, name = rocket_reference(constructor, imports).rpartition("::")
    return unless owner.in?("rocket::Route", "rocket::route::Route")
    return unless name.in?("new", "ranked")
    args = factory_args(call)
    args if args.size == (name == "new" ? 3 : 4)
  end

  private def route_method(node, source, imports) : String?
    ref = rocket_reference(TS.node_text(node, source), imports)
    return unless ref.starts_with?("rocket::http::Method::")
    method = ref.lchop("rocket::http::Method::").downcase
    method.upcase if rocket_method?(method)
  end

  private def constructed_endpoint(route, prefix, method, uri, path, source)
    return unless uri.starts_with?('/')
    url = Noir::URLPath.join(prefix, canonicalize_rocket_path(uri), :rooted_mount)
    params = extract_params(uri, nil, nil, source, path)
    details = Details.new(PathInfo.new(path, TS.node_start_row(route) + 1))
    Endpoint.new(url, method, params, details)
  end

  private def factory_args(call)
    items = [] of Node
    if args = TS.field(call, "arguments")
      TS.each_named_arg(args) { |arg| items << arg }
    end
    items
  end

  private def factory_tail(function)
    body = TS.field(function, "body") || return
    tail = nil.as(Node?)
    TS.each_named_arg(body) { |expr| tail = expr }
    tail
  end

  private def factory_parameters(function, source)
    params = TS.field(function, "parameters") || return
    names = [] of String
    TS.each_named_arg(params) do |param|
      pattern = TS.field(param, "pattern") || return
      return unless TS.node_type(pattern) == "identifier"
      # A mutable parameter can replace the path before the push.
      return if find_named_child(param, "mutable_specifier")
      type = TS.field(param, "type") || return
      return if find_named_child(type, "mutable_specifier")
      names << TS.node_text(pattern, source)
    end
    names
  end

  private def collect_generated_routes(ref, call, prefix, path, source, bindings)
    file, name, _ = resolve_rust_fn(ref, path) || return
    src = read_file_content(file)
    return unless src.includes?("push") && src.includes?("Route") && src.matches?(/::\s*(?:new|ranked)\b/)
    return unless accepted_rust_files.includes?(file)
    TS.parse_rust(src) do |root|
      regions = RustEngine.collect_cfg_test_regions(src)
      factory = Factory.new(file, src, root, prefix, rust_imports(file, src), regions)
      function = factory_function(factory, name) || next
      tail = factory_tail(function) || next
      next unless TS.node_type(tail) == "identifier"
      args = factory_args(call)
      params = factory_parameters(function, src) || next
      next unless args.size == params.size
      values = Values.new
      params.each_with_index do |param, i|
        value = bindings.resolve(args[i])
        if TS.node_type(value) == "reference_expression"
          value = bindings.resolve(TS.field(value, "value") || next)
        end
        if TS.node_type(value) == "struct_expression"
          bind_route_options(values, param, value, source, path)
        elsif literal = factory_literal(value, source, path)
          values[param] = literal
        end
      end
      body = TS.field(function, "body") || next
      return true if generated_vector(factory, body, tail, values)
    end
    false
  end

  private def factory_function(factory, name)
    span = factory.imports.fns[name]? || return
    TS.each_named_child(factory.root) do |item|
      return item if TS.node_type(item) == "function_item" && LibTreeSitter.ts_node_start_byte(item) == span.start
    end
    nil
  end

  # Only accept pushes into the vector returned by the collector. Keep the
  # endpoints provisional until all uses pass the append-only check.
  private def generated_vector(factory, body, tail, values)
    source = factory.source
    vector = TS.node_text(tail, source)
    use = Regex.new("\\b#{Regex.escape(vector.lchop("r#"))}\\b")
    stop = LibTreeSitter.ts_node_start_byte(tail).to_i
    pending = [] of Endpoint
    started = false
    TS.each_named_arg(body) do |stmt|
      start = LibTreeSitter.ts_node_start_byte(stmt).to_i
      break if start >= stop
      next if RustEngine.inside_test_region?(stmt, factory.regions)
      finish = Math.min(stop, LibTreeSitter.ts_node_end_byte(stmt).to_i)
      code = Noir::RustCodeView.byte_view(source.byte_slice(start, finish - start))
      return if code.matches?(/\breturn\b/)
      if finish == stop
        return if code.matches?(use)
        break
      end
      if TS.node_type(stmt) == "let_declaration"
        pattern = TS.field(stmt, "pattern") || return
        name = TS.node_text(pattern, source)
        # A local shadow must not inherit a caller's options.
        values.reject! { |key, _| key == name || key.starts_with?("#{name}.") }
        if name == vector
          return if started || !find_named_child(stmt, "mutable_specifier")
          initializer = TS.field(stmt, "value") || return
          return unless TS.node_text(initializer, source).matches?(/\A(?:(?:std::vec::)?Vec::new\(\s*\)|vec!\[\s*\])\z/)
          started = true
          next
        end
      end
      next unless code.matches?(use)
      return unless started && factory_statement(factory, stmt, vector, values, pending)
    end
    return if !started || pending.empty?
    result.concat(pending)
    true
  end

  private def factory_statement(factory, stmt, vector, values, pending) : Bool
    source = factory.source
    node = TS.node_type(stmt) == "expression_statement" ? TS.first_named_arg(stmt) : stmt
    return false unless node
    case TS.node_type(node)
    when "call_expression"
      return factory_push(factory, node, vector, values, pending)
    when "for_expression"
      pattern = TS.field(node, "pattern") || return false
      items = TS.field(node, "value") || return false
      block = TS.field(node, "body") || return false
      return false unless TS.node_type(pattern) == "identifier"
      key = TS.node_text(pattern, source)
      methods = factory_methods(factory, items)
      return false if key == vector
      methods.each do |method|
        return false unless factory_push_block(factory, block, vector, values.merge({key => method}), pending)
      end
      return true unless methods.empty?
    when "if_expression"
      condition = TS.field(node, "condition") || return false
      block = TS.field(node, "consequence") || return false
      return false if TS.field(node, "alternative")
      if bound = factory_condition(condition, source, values)
        return factory_push_block(factory, block, vector, bound, pending)
      end
    else
      return false
    end
    # A dynamic branch cannot supply a known route, but it must not
    # invalidate the vector either (e.g. an optional call to clear()).
    code = Noir::RustCodeView.byte_view(TS.node_text(node, source))
    !code.matches?(/\b#{Regex.escape(vector)}\b(?!\s*\.\s*push\s*\()/)
  end

  private def factory_push_block(factory, block, vector, values, pending)
    TS.each_named_arg(block) do |stmt|
      next if RustEngine.inside_test_region?(stmt, factory.regions) || TS.node_type(stmt) == "attribute_item"
      call = TS.node_type(stmt) == "expression_statement" ? TS.first_named_arg(stmt) : stmt
      return false unless call && factory_push(factory, call, vector, values, pending)
    end
    true
  end

  private def factory_methods(factory, items) : Array(String)
    methods = [] of String
    if TS.node_type(items) == "identifier"
      bindings = Noir::RustBindings.new(factory.source, factory.regions, immutable_only: true)
      if local = bindings.lookup(items)
        items = local.value || return methods
      else
        items = method_array_constant(factory, TS.node_text(items, factory.source)) || return methods
      end
    end
    return methods unless TS.node_type(items) == "array_expression"
    # In [method; count] the first child is not a registration when
    # count is zero. Unknown counts cannot establish reachability.
    if length = TS.field(items, "length")
      return methods unless (TS.node_text(length, factory.source).to_i? || 0) > 0
    end
    TS.each_named_arg(items) do |item|
      next if RustEngine.inside_test_region?(item, factory.regions)
      if method = route_method(item, factory.source, factory.imports)
        methods << method unless methods.includes?(method)
      end
    end
    methods
  end

  private def method_array_constant(factory, name)
    found = nil.as(Node?)
    TS.each_named_child(factory.root) do |item|
      next unless TS.node_type(item) == "const_item"
      next if RustEngine.inside_test_region?(item, factory.regions)
      ident = TS.field(item, "name") || next
      next unless TS.node_text(ident, factory.source) == name
      return if found
      found = TS.field(item, "value")
    end
    found
  end

  private def factory_push(factory, call, vector, values, pending) : Bool
    source = factory.source
    return false unless TS.node_type(call) == "call_expression"
    return false if TS.node_has_error?(call)
    fn = TS.field(call, "function") || return false
    field = TS.field(fn, "field") || return false
    receiver = TS.field(fn, "value") || return false
    return false unless TS.node_text(receiver, source) == vector && TS.node_text(field, source) == "push"
    args = factory_args(call)
    return false unless args.size == 1
    route = args.first
    return false if Noir::RustCodeView.byte_view(TS.node_text(route, source)).matches?(/\b#{Regex.escape(vector)}\b/)
    return true unless TS.node_type(route) == "call_expression"
    pair = factory_route_args(factory, route) || return true
    method = values[TS.node_text(pair[0], source)]? || route_method(pair[0], source, factory.imports) || return true
    return true unless rocket_method?(method.downcase)
    uri = factory_value(pair[1], source, values) || factory_literal(pair[1], source, factory.path) || return true
    if endpoint = constructed_endpoint(route, factory.prefix, method, uri, factory.path, source)
      pending << endpoint
    end
    true
  end

  # Accept a helper only if its return expression maps two of its formal
  # parameters directly to the Rocket constructor's method and path slots.
  private def factory_route_args(factory, route)
    source = factory.source
    if args = route_constructor_args(route, source, factory.imports)
      return {args[-3], args[-2]}
    end
    name = collector_ref(route, source) || return
    helper = factory_function(factory, name) || return
    params = factory_parameters(helper, source) || return
    inputs = factory_args(route)
    return unless inputs.size == params.size
    body = TS.field(helper, "body") || return
    return unless TS.named_arg_count(body) == 1
    tail = factory_tail(helper) || return
    args = route_constructor_args(tail, source, factory.imports) || return
    method = params.index(TS.node_text(args[-3], source)) || return
    uri = params.index(TS.node_text(args[-2], source)) || return
    {inputs[method], inputs[uri]}
  end

  private def factory_condition(condition, source, values)
    if TS.node_type(condition) == "let_condition"
      pattern = TS.field(condition, "pattern") || return
      match = TS.node_text(pattern, source).match(/\ASome\(\s*(\w+)\s*\)\z/) || return
      value = TS.field(condition, "value") || return
      literal = factory_value(value, source, values) || return
      return values.merge({match[1] => literal})
    end
    values if factory_value(condition, source, values) == "true" || TS.node_text(condition, source) == "true"
  end

  private def factory_value(expr, source, values)
    key = TS.node_text(expr, source).lchop('&').strip.sub(/\.(?:as_deref|as_ref|as_str)\(\)\z/, "")
    values[key]?
  end

  private def factory_literal(expr, source, path, depth = 0) : String?
    return if depth > 4
    case TS.node_type(expr)
    when "boolean_literal"
      return TS.node_text(expr, source)
    when "call_expression"
      fn = TS.field(expr, "function") || return
      args = factory_args(expr)
      if TS.node_text(fn, source) == "Some" && args.size == 1
        return factory_literal(args.first, source, path, depth + 1)
      end
      field = TS.field(fn, "field") || return
      return unless args.empty? && TS.node_text(field, source).in?("into", "to_owned", "to_string")
      receiver = TS.field(fn, "value") || return
      return factory_literal(receiver, source, path, depth + 1)
    end
    resolve_rust_str(expr, source, path)
  end

  # Apply explicit fields last. An unknown value or None masks the default
  # just as a literal override does, even across workspace re-exports.
  private def bind_route_options(values, param, options, source, path)
    type = TS.field(options, "name") || return
    body = TS.field(options, "body") || return
    if base = find_named_child(body, "base_field_initializer")
      if TS.node_text(base, source).matches?(/\A\.\.\s*Default::default\(\s*\)\z/)
        bind_route_defaults(values, param, TS.node_text(type, source), path)
      end
    end
    bind_route_fields(values, param, body, source, path)
  end

  private def bind_route_defaults(values, param, type, path)
    file, name = resolve_rust_item(type, path, RustEngine::RustItemKind::Struct) || return
    source = read_file_content(file)
    regions = RustEngine.collect_cfg_test_regions(source)
    TS.parse_rust(source) do |root|
      initializers = [] of Node
      TS.each_named_child(root) do |item|
        next unless TS.node_type(item) == "impl_item"
        next if RustEngine.inside_test_region?(item, regions)
        trait = TS.field(item, "trait") || next
        target = TS.field(item, "type") || next
        next unless TS.node_text(trait, source) == "Default" && TS.node_text(target, source) == name
        body = TS.field(item, "body") || next
        function = find_named_child(body, "function_item") || next
        function_body = TS.field(function, "body") || next
        next unless TS.named_arg_count(function_body) == 1
        expression = factory_tail(function) || next
        next unless TS.node_type(expression) == "struct_expression"
        fields = TS.field(expression, "body") || next
        initializers << fields
      end
      bind_route_fields(values, param, initializers.first, source, file) if initializers.size == 1
    end
  end

  private def bind_route_fields(values, param, body, source, path)
    TS.each_named_child(body) do |field|
      case TS.node_type(field)
      when "field_initializer"
        name = TS.field(field, "field") || next
        key = "#{param}.#{TS.node_text(name, source)}"
        values.delete(key)
        expr = TS.field(field, "value") || next
        if literal = factory_literal(expr, source, path)
          values[key] = literal
        end
      when "shorthand_field_initializer"
        values.delete("#{param}.#{TS.node_text(field, source)}")
      end
    end
  end
end
