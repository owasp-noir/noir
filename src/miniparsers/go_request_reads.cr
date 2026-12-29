# Exact request reads on the already parsed Go tree. Inspect one expression
# at a time: a containing call must not rescan its arguments as source text.
module Noir::GoRequestParamExtractor
  record ReadLocal, local : GoBinding::Local, scope : LibTreeSitter::TSNode
  record ReadScope, requests : Set(String)?, closures : Set(String), bindings : Set(String), locals : Hash(String, ReadLocal), method_write : Bool = false

  private def request_read(node, source, method, ctx) : Param?
    kind = nil
    if Noir::TreeSitter.node_type(node) == "index_expression"
      return if request_index_write?(node)
      operand = Noir::TreeSitter.field(node, "operand") || return
      kind = request_collection(operand, source, ctx, indexed: true)
      key = Noir::TreeSitter.field(node, "index")
    else
      function = Noir::TreeSitter.field(node, "function") || return
      return unless Noir::TreeSitter.node_type(function) == "selector_expression"
      name = GoBinding.node_field(function, "field", source)
      return unless name.in?("Get", "Has", "Values", "Cookie", "CookiesNamed", "FormValue", "PostFormValue", "FormFile", "PathValue", "UserAgent", "Referer")
      operand = Noir::TreeSitter.field(function, "operand") || return
      args = Noir::TreeSitter.field(node, "arguments") || return
      if name.in?("UserAgent", "Referer")
        return unless TS.named_arg_count(args) == 0 && request_receiver?(operand, source, ctx)
        return Param.new(name == "UserAgent" ? "User-Agent" : "Referer", "", "header")
      end
      return unless Noir::TreeSitter.named_arg_count(args) == 1
      key = Noir::TreeSitter.first_named_arg(args)
      if {"Get", "Has", "Values"}.includes?(name)
        kind = request_collection(operand, source, ctx)
        return if (name == "Values" && kind != "header") || (name == "Has" && kind == "header")
      elsif request_receiver?(operand, source, ctx)
        kind = case name
               when "Cookie", "CookiesNamed"    then "cookie"
               when "PathValue"                 then "path"
               when "FormValue"                 then "form_value"
               when "PostFormValue", "FormFile" then "form"
               end
      end
    end
    return unless kind && key
    value = request_key(key, source, ctx) || return
    return if value.empty?
    Param.new(value, "", kind == "form_value" ? form_value_param_type(method) : kind)
  end

  # Shared by request accessors and decoded JSON map indexes.
  def request_key(node, source, ctx, depth = 0) : String?
    return if depth > 16
    case Noir::TreeSitter.node_type(node)
    when "interpreted_string_literal", "raw_string_literal"
      decode_string_literal(node, source)
    when "identifier"
      name = Noir::TreeSitter.node_text(node, source)
      if local = request_local(name, node, source, ctx)
        if Noir::TreeSitter.node_type(local.declaration) == "range_clause"
          binding = ctx.range_binding || return
          return binding.value if binding.name == name && binding.clause_id == local.declaration.id
          return
        end
        value = local.value
        value ? request_key(value, source, ctx, depth + 1) : (local.parameter ? ctx.parameter_bindings.try(&.[name]?) : nil)
      else
        ctx.bindings[name]?
      end
    when "parenthesized_expression"
      Noir::TreeSitter.first_named_arg(node).try { |child| request_key(child, source, ctx, depth + 1) }
    when "binary_expression"
      return unless GoBinding.node_field(node, "operator", source) == "+"
      left = Noir::TreeSitter.field(node, "left") || return
      right = Noir::TreeSitter.field(node, "right") || return
      head = request_key(left, source, ctx, depth + 1) || return
      tail = request_key(right, source, ctx, depth + 1) || return
      head + tail
    end
  end

  private def request_receiver?(node, source, ctx, depth = 0) : Bool
    return false if depth > 16
    case Noir::TreeSitter.node_type(node)
    when "parenthesized_expression"
      child = Noir::TreeSitter.first_named_arg(node)
      !child.nil? && request_receiver?(child, source, ctx, depth + 1)
    when "identifier"
      name = Noir::TreeSitter.node_text(node, source)
      return true if ctx.scope.try(&.requests.try(&.includes?(name)))
      if local = request_local(name, node, source, ctx)
        if value = local.value
          return request_receiver?(value, source, ctx, depth + 1)
        end
        return false unless local.parameter
        return http_request_type?(local.type, ctx.resolver, ctx.file)
      end
      ctx.requests.try(&.includes?(name)) != false
    when "call_expression"
      function = Noir::TreeSitter.field(node, "function") || return false
      return false unless {"WithContext", "Clone"}.includes?(GoBinding.node_field(function, "field", source))
      args = Noir::TreeSitter.field(node, "arguments") || return false
      return false unless Noir::TreeSitter.named_arg_count(args) == 1
      receiver = Noir::TreeSitter.field(function, "operand") || return false
      request_receiver?(receiver, source, ctx, depth + 1)
    else
      false
    end
  end

  private def http_request_type?(type, resolver, file, depth = 0) : Bool
    return false if depth > 16
    type = type.strip.lchop('*').strip
    return false if Noir::GoCalleeExtractor::BUILTINS.includes?(type)
    qualifier, _, name = type.rpartition('.')
    if name == "Request" && !qualifier.empty?
      path = file.try { |path| resolver.try(&.aliases(path)[qualifier]?) }
      return true if path ? path == "net/http" : qualifier == "http"
    end
    if file && resolver && (target = resolver.structs.alias_target(type, file))
      return http_request_type?(target[1], resolver, target[0], depth + 1)
    end
    false
  end

  # Index bindings once per body. Only a single declaration with no other
  # write or shadow can use the fast path, and only inside its lexical scope.
  private def read_scope(body, source, requests, index_parameters = false) : ReadScope
    stable = requests.try(&.dup)
    closures = Set(String).new
    bindings = Set(String).new
    locals = Hash(String, ReadLocal).new
    scope = ReadScope.new(stable, closures, bindings, locals)
    return scope unless index_parameters || source.includes?('=') || source.includes?('&') || source.includes?("var") || source.includes?("const") || nested_function?(source)
    method_write = false
    counts = Hash(String, Int32).new(0)
    add = ->(name : String, local : GoBinding::Local?) do
      counts[name] += 1
      bindings << name
      stable.try &.delete(name)
      if local && (local.value || local.parameter) && (owner = binding_scope(local.declaration))
        locals[name] = ReadLocal.new(local, owner)
        closures << name if (value = local.value) && TS.go_node_type(Noir::TreeSitter.unwrap_expression(value)) == "func_literal"
      end
    end
    Noir::TreeSitter.walk(body) do |node|
      type = TS.go_node_type(node)
      if {"short_var_declaration", "assignment_statement", "var_spec", "const_spec"}.includes?(type)
        declaration = type == "var_spec" || type == "const_spec"
        left = declaration ? node : (Noir::TreeSitter.field(node, "left") || next)
        values = Noir::TreeSitter.field(node, declaration ? "value" : "right")
        expressions = [] of LibTreeSitter::TSNode
        values.try { |list| Noir::TreeSitter.each_named_arg(list) { |value| expressions << value } }
        slot = 0
        Noir::TreeSitter.each_named_arg(left) do |id|
          unless TS.go_node_type(id) == "identifier"
            if type == "assignment_statement"
              target = TS.unwrap_expression(id)
              if TS.node_type?(target, "selector_expression")
                method_write = true if GoBinding.node_field(target, "field", source).in?("Method", "Request")
              end
            end
            slot += 1 unless declaration
            next
          end
          name = Noir::TreeSitter.node_text(id, source)
          if name == "_"
            slot += 1
            next
          end
          local = GoBinding::Local.new(declaration ? GoBinding.node_field(node, "type", source) : "", expressions[slot]?, node)
          add.call(name, local)
          slot += 1
        end
      elsif {"parameter_declaration", "range_clause", "receive_statement"}.includes?(type)
        left = type == "parameter_declaration" ? node : Noir::TreeSitter.field(node, "left")
        parameter = if index_parameters && type == "parameter_declaration"
                      GoBinding::Local.new(GoBinding.node_field(node, "type", source), nil, node, parameter: true)
                    end
        left.try do |list|
          Noir::TreeSitter.each_named_arg(list) do |id|
            add.call(Noir::TreeSitter.node_text(id, source), parameter) if TS.go_node_type(id) == "identifier"
          end
        end
      elsif type == "type_switch_statement"
        name = GoBinding.node_field(node, "alias", source)
        add.call(name, nil) if name.matches?(GoBinding::IDENT)
      elsif type == "unary_expression" && GoBinding.node_field(node, "operator", source) == "&"
        name = GoBinding.node_field(node, "operand", source)
        add.call(name, nil) if name.matches?(GoBinding::IDENT)
      end
    end
    locals.reject! { |name, _| counts[name] != 1 }
    method_write ? scope.copy_with(method_write: true) : scope
  end

  private def nested_function?(source) : Bool
    first = source.index("func")
    !first.nil? && !source.index("func", first + 4).nil?
  end

  private def multipart_form?(node, source, ctx, depth) : Bool
    return false if depth > 16
    node = TS.unwrap_expression(node)
    case TS.go_node_type(node)
    when "identifier"
      local = request_local(TS.node_text(node, source), node, source, ctx)
      value = local.try(&.value) || return false
      multipart_form?(value, source, ctx, depth + 1)
    when "selector_expression"
      return false unless GoBinding.node_field(node, "field", source) == "MultipartForm"
      receiver = TS.field(node, "operand") || return false
      request_receiver?(receiver, source, ctx, depth + 1)
    else
      false
    end
  end

  private def request_collection(node, source, ctx, depth = 0, indexed = false) : String?
    return if depth > 16
    case Noir::TreeSitter.node_type(node)
    when "selector_expression"
      name = GoBinding.node_field(node, "field", source)
      # multipart.Form exposes plain maps, unlike url.Values with Get/Has.
      if indexed && name.in?("File", "Value")
        form = TS.field(node, "operand") || return
        return "form" if multipart_form?(form, source, ctx, depth + 1)
        return
      end
      return unless {"Header", "Form", "PostForm"}.includes?(name)
      receiver = Noir::TreeSitter.field(node, "operand") || return
      return unless request_receiver?(receiver, source, ctx)
      case name
      when "Header"   then "header"
      when "Form"     then "form_value"
      when "PostForm" then "form"
      end
    when "call_expression"
      function = Noir::TreeSitter.field(node, "function") || return
      return unless Noir::TreeSitter.node_type(function) == "selector_expression" && GoBinding.node_field(function, "field", source) == "Query"
      args = Noir::TreeSitter.field(node, "arguments") || return
      return unless Noir::TreeSitter.named_arg_count(args) == 0
      url = Noir::TreeSitter.field(function, "operand") || return
      return unless Noir::TreeSitter.node_type(url) == "selector_expression" && GoBinding.node_field(url, "field", source) == "URL"
      receiver = Noir::TreeSitter.field(url, "operand") || return
      "query" if request_receiver?(receiver, source, ctx)
    when "identifier"
      name = Noir::TreeSitter.node_text(node, source)
      if local = request_local(name, node, source, ctx)
        local.value.try { |value| request_collection(value, source, ctx, depth + 1, indexed) }
      end
    when "parenthesized_expression"
      Noir::TreeSitter.first_named_arg(node).try { |child| request_collection(child, source, ctx, depth + 1, indexed) }
    end
  end

  # Closures capture variables, so read a captured binding at invocation.
  # Keep its original lexical binding when the caller shadows the name.
  private def scoped_local(scope, name, node) : GoBinding::Local?
    cached = scope.try(&.locals[name]?) || return
    at = LibTreeSitter.ts_node_start_byte(node)
    if LibTreeSitter.ts_node_end_byte(cached.local.declaration) <= at &&
       LibTreeSitter.ts_node_start_byte(cached.scope) <= at < LibTreeSitter.ts_node_end_byte(cached.scope)
      cached.local
    end
  end

  private def local_closure_targets(name, node, source, ctx, depth = 0) : Array(LibTreeSitter::TSNode)
    return [] of LibTreeSitter::TSNode if depth > 16
    if local = scoped_local(ctx.scope, name, node)
      if value = local.value
        value = Noir::TreeSitter.unwrap_expression(value)
        type = Noir::TreeSitter.node_type(value)
        return [value] if type == "func_literal"
        return local_closure_targets(Noir::TreeSitter.node_text(value, source), value, source, ctx, depth + 1) if type == "identifier"
      end
      return [] of LibTreeSitter::TSNode
    end
    return [] of LibTreeSitter::TSNode unless ctx.scope.try(&.closures.includes?(name))
    GoBinding.assigned_closures(name, node, source)
  end

  # Callback parameters invoked by an immediately applied handler wrapper.
  # Its returned closure has its own incoming request and method branches.
  def handler_callback_calls(root, source, method, resolver, file) : Set(String)
    invoked = Set(String).new
    declaration = parameter_owner(root) || return invoked
    body = Noir::TreeSitter.field(declaration, "body") || return invoked
    requests = request_params(declaration, source, resolver, file) || Set(String).new
    scope = read_scope(body, source, requests)
    collect = ->(node : LibTreeSitter::TSNode, names : Set(String)) do
      reachable_nodes(node, source, method, names) do |child|
        next unless Noir::TreeSitter.node_type(child) == "call_expression"
        invoked << GoBinding.node_field(child, "function", source).rchop(".ServeHTTP")
      end
    end
    collect.call(body, scope.requests || requests)
    if Noir::TreeSitter.field(declaration, "result")
      ctx = Context.new(resolver, file, source.lines, Hash(String, String).new, requests: requests, scope: scope)
      each_returned_handler(declaration, body, source, method, ctx) do |closure, _|
        if closure_body = Noir::TreeSitter.field(closure, "body")
          names = request_params(closure, source, resolver, file) || requests
          closure_scope = read_scope(closure_body, source, names)
          collect.call(closure_body, closure_scope.requests || names)
        end
      end
    end
    invoked
  end

  # Only a registered factory's own returns produce serving handlers. A
  # callback's return and an unused helper result must stay out of this walk.
  private def each_returned_handler(declaration, body, source, method, ctx, &block : LibTreeSitter::TSNode, LibTreeSitter::TSNode ->)
    reachable_nodes(body, source, method, ctx.scope.try(&.requests) || ctx.requests, ctx.route_path) do |node|
      next unless Noir::TreeSitter.node_type(node) == "return_statement"
      owner = Noir::TreeSitter.parent(node)
      while owner && !{"func_literal", "function_declaration", "method_declaration"}.includes?(Noir::TreeSitter.node_type(owner))
        owner = Noir::TreeSitter.parent(owner)
      end
      next unless owner && owner.id == declaration.id
      values = Noir::TreeSitter.first_named_arg(node) || next
      Noir::TreeSitter.each_named_arg(values) do |expression|
        value = Noir::TreeSitter.unwrap_expression(expression)
        case Noir::TreeSitter.node_type(value)
        when "func_literal"
          block.call(value, node)
        when "identifier"
          local_closure_targets(Noir::TreeSitter.node_text(value, source), value, source, ctx).each { |closure| block.call(closure, node) }
        end
      end
    end
  end

  private def request_local(name, node, source, ctx) : GoBinding::Local?
    if cached = scoped_local(ctx.scope, name, node)
      return cached
    end
    local = GoBinding.local(name, node, source) || return
    at = node
    ctx.captures.try &.reverse_each do |closure, site|
      start = LibTreeSitter.ts_node_start_byte(closure)
      next unless start <= LibTreeSitter.ts_node_start_byte(at) < LibTreeSitter.ts_node_end_byte(closure)
      next unless LibTreeSitter.ts_node_start_byte(local.declaration) < start
      origin = binding_origin(local, name, source)
      if candidate = GoBinding.local(name, site, source)
        if binding_origin(candidate, name, source).id == origin.id
          local = candidate
        elsif scope = binding_scope(origin)
          child = site
          while parent = Noir::TreeSitter.parent(child)
            break if parent.id == scope.id
            child = parent
          end
          local = GoBinding.local(name, child, source) || local
        end
      end
      at = site
    end
    local
  end

  private def binding_origin(local, name, source) : LibTreeSitter::TSNode
    16.times do
      break unless Noir::TreeSitter.node_type(local.declaration) == "assignment_statement"
      previous = GoBinding.local(name, local.declaration, source) || break
      break if previous.declaration.id == local.declaration.id
      local = previous
    end
    local.declaration
  end

  private def binding_scope(node) : LibTreeSitter::TSNode?
    while parent = Noir::TreeSitter.parent(node)
      return parent if {"block", "statement_list", "expression_case", "default_case", "type_case", "if_statement", "for_statement", "expression_switch_statement", "type_switch_statement"}.includes?(Noir::TreeSitter.node_type(parent))
      if {"function_declaration", "method_declaration", "func_literal"}.includes?(Noir::TreeSitter.node_type(parent))
        return Noir::TreeSitter.field(parent, "body")
      end
      node = parent
    end
    nil
  end

  private def request_index_write?(node) : Bool
    parent = Noir::TreeSitter.parent(node) || return false
    while Noir::TreeSitter.node_type?(parent, "parenthesized_expression")
      parent = Noir::TreeSitter.parent(parent) || return false
    end
    return false unless Noir::TreeSitter.node_type(parent) == "expression_list"
    assignment = Noir::TreeSitter.parent(parent) || return false
    return false unless Noir::TreeSitter.node_type(assignment) == "assignment_statement"
    left = Noir::TreeSitter.field(assignment, "left") || return false
    LibTreeSitter.ts_node_start_byte(left) == LibTreeSitter.ts_node_start_byte(parent)
  end

  # Three-valued evaluation: nil keeps both branches reachable. A known
  # request method or path can still settle part of a compound condition.
  private def request_condition(node, source, verb, requests, route_path = nil, depth = 0) : Bool?
    return if depth > 16
    case Noir::TreeSitter.node_type(node)
    when "identifier"
      # Follow a saved predicate only for a single, unmodified local.
      return unless requests.is_a?(FrameworkGuard)
      local = scoped_local(requests.ctx.scope, TS.node_text(node, source), node) || return
      value = local.value || return
      request_condition(value, source, verb, requests, route_path, depth + 1)
    when "parenthesized_expression"
      Noir::TreeSitter.first_named_arg(node).try { |child| request_condition(child, source, verb, requests, route_path, depth + 1) }
    when "unary_expression"
      return unless GoBinding.node_field(node, "operator", source) == "!"
      operand = Noir::TreeSitter.field(node, "operand") || return
      value = request_condition(operand, source, verb, requests, route_path, depth + 1)
      !value unless value.nil?
    when "binary_expression"
      left = Noir::TreeSitter.field(node, "left") || return
      right = Noir::TreeSitter.field(node, "right") || return
      op = GoBinding.node_field(node, "operator", source)
      if op == "&&" || op == "||"
        a = request_condition(left, source, verb, requests, route_path, depth + 1)
        b = request_condition(right, source, verb, requests, route_path, depth + 1)
        if op == "&&"
          return false if a == false || b == false
          return true if a == true && b == true
        else
          return true if a == true || b == true
          return false if a == false && b == false
        end
      elsif op == "==" || op == "!="
        a = request_condition_string(left, source, verb, requests, route_path, depth + 1)
        b = request_condition_string(right, source, verb, requests, route_path, depth + 1)
        return (a == b) == (op == "==") if a && b
      end
      nil
    when "true"
      true
    when "false"
      false
    end
  end

  private def request_condition_string(node, source, verb, requests, route_path = nil, depth = 0) : String?
    if requests.is_a?(FrameworkGuard)
      return framework_condition_string(node, source, verb, requests, depth)
    end
    return if depth > 16
    case Noir::TreeSitter.node_type(node)
    when "interpreted_string_literal", "raw_string_literal"
      decode_string_literal(node, source)
    when "parenthesized_expression"
      Noir::TreeSitter.first_named_arg(node).try { |child| request_condition_string(child, source, verb, requests, route_path, depth + 1) }
    when "selector_expression"
      operand = Noir::TreeSitter.field(node, "operand") || return
      name = GoBinding.node_field(node, "field", source)
      if Noir::TreeSitter.node_type(operand) == "identifier"
        receiver = Noir::TreeSitter.node_text(operand, source)
        return verb if name == "Method" && verb != "ANY" && requests.try(&.includes?(receiver))
        if receiver == "http" && name.starts_with?("Method")
          method = name.lchop("Method").upcase
          return method if ALLOWED_HTTP_METHODS.includes?(method)
        end
      elsif name == "Path" && route_path && Noir::TreeSitter.node_type(operand) == "selector_expression" &&
            GoBinding.node_field(operand, "field", source) == "URL"
        request = Noir::TreeSitter.field(operand, "operand") || return
        return route_path if requests.try(&.includes?(Noir::TreeSitter.node_text(request, source)))
      end
      nil
    end
  end
end
