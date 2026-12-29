# Resolve the receiver at the use site before interpreting methods like
# Query, Get and Cookie as reads from the incoming request.
module Noir::GoRequestParamExtractor
  alias TS = Noir::TreeSitter

  FIBER_GATE = /Quer|Get|Param|Form|Cookie|Parser|Header|PostArgs|Peek|UserAgent|Referer|ContentType/

  private def context_framework(name)
    case name
    when "gin"   then :gin
    when "echo"  then :echo
    when "fiber" then :fiber
    end
  end

  def apply_context_reads(lines, endpoints, file, resolver, middleware = false)
    framework = context_framework(resolver.framework) || return
    gate = framework == :fiber ? FIBER_GATE : GoContextReads::GATE
    return if endpoints.empty? || lines.none?(&.matches?(gate))
    # Synthetic library reads and individual builder lines have no signature.
    unless lines.any?(&.includes?("func"))
      return if framework == :fiber
      return GoContextReads.apply(lines, endpoints, framework, middleware)
    end

    return if direct_context_reads?(lines, endpoints, file, resolver, framework, middleware)

    text = lines.size == 1 ? lines.first : lines.join("\n")
    resolver.with_binding_tree(text, file) do |root, source|
      scope = read_scope(root, source, nil, index_parameters: true)
      ctx = Context.new(resolver, file, lines, resolver.constants(File.dirname(file)), scope: scope)
      guard = framework_guard(root, source, ctx, framework, include_literals: true)
      groups = guard && endpoints.size > 1 ? endpoints.group_by(&.method).values : [endpoints]
      groups.each do |targets|
        seen = Set({String, String}).new
        each_context_node(root, source, targets.first.method, guard) do |node|
          type = TS.go_node_type(node)
          next unless type == "call_expression" || type == "index_expression"
          case read = context_read(node, source, ctx, framework)
          when Tuple
            next unless seen.add?(read)
            add_context_read(targets, framework, middleware, read[0], read[1])
          when Array
            read.each { |param| add_context_read(targets, framework, middleware, param.name, param.param_type, param) }
          end
        end
      end
    end
  end

  private def add_context_read(targets, framework, middleware, name, kind, param = nil)
    return GoContextReads.add(targets, framework, middleware, name, kind) unless framework == :fiber
    targets.each do |ep|
      next if ep.url.empty? || ep.method.empty?
      next if middleware && kind == "path" && !Noir::GoNamedHandler.path_slot?(ep.url, name)
      ep.push_param(param || Param.new(name, "", kind))
    end
  end

  private def each_context_node(root, source, verb, guard, &block : LibTreeSitter::TSNode ->)
    if guard
      reachable_nodes(root, source, verb, guard, &block)
    else
      TS.walk(root, &block)
    end
  end

  # Method tests in both accessor and binding passes use the same typed
  # receiver. An explicit method override makes the registered verb unsafe
  # to assume anywhere in this fragment.
  # Recursive walks share one guard instead of copying its entire context.
  private class FrameworkGuard
    getter ctx : Context, framework : Symbol
    getter? include_literals : Bool

    def initialize(@ctx, @framework, @include_literals)
    end
  end

  private def framework_guard(root, source, ctx, framework, include_literals = false)
    return unless ctx.lines.any?(&.includes?("Method"))
    # Field assignments were already indexed with the local bindings.
    return if ctx.scope.try(&.method_write)
    guard = FrameworkGuard.new(ctx, framework, include_literals)
    return guard if framework == :gin

    changed = false
    TS.walk(root) do |node|
      next if changed || !TS.node_type?(node, "call_expression")
      args = TS.field(node, "arguments") || next
      next if TS.named_arg_count(args) == 0
      function = TS.field(node, "function") || next
      selector = context_selector(function, source, ctx) || next
      changed = true if GoBinding.node_field(selector, "field", source).in?("SetRequest", "Method")
    end
    guard unless changed
  end

  private def framework_condition_string(node, source, verb, guard, depth) : String?
    return if depth > 16
    ctx = guard.ctx
    framework = guard.framework
    node = TS.unwrap_expression(node)
    case TS.go_node_type(node)
    when "identifier"
      name = TS.node_text(node, source)
      if local = request_local(name, node, source, ctx)
        value = local.value || return
        return framework_condition_string(value, source, verb, guard, depth + 1)
      end
      ctx.bindings[name]?
    when "selector_expression"
      receiver = TS.field(node, "operand") || return
      field = GoBinding.node_field(node, "field", source)
      if field == "Method"
        return verb if verb != "ANY" && context_origin(receiver, source, ctx, framework) == :request
      elsif field.starts_with?("Method") && TS.node_type?(receiver, "identifier")
        qualifier = TS.node_text(receiver, source)
        file = ctx.file || return
        path = ctx.resolver.try(&.aliases(file)[qualifier]?)
        return unless path == "net/http" || (framework == :fiber && path && fiber_package?(path))
        return if request_local(qualifier, receiver, source, ctx)
        method = field.lchop("Method").upcase
        return method if ALLOWED_HTTP_METHODS.includes?(method)
      end
      nil
    when "call_expression"
      return unless framework == :fiber && verb != "ANY"
      args = TS.field(node, "arguments") || return
      return unless TS.named_arg_count(args) == 0
      function = TS.field(node, "function") || return
      selector = context_selector(function, source, ctx) || return
      return unless GoBinding.node_field(selector, "field", source) == "Method"
      receiver = TS.field(selector, "operand") || return
      verb if context_origin(receiver, source, ctx, framework) == :context
    else
      request_key(node, source, ctx)
    end
  end

  # Avoid reparsing a handler made entirely of literal calls. No line can
  # introduce a binding or a nested expression. Commit the reads only after
  # validating the whole fragment, including its receiver and import.
  DIRECT_SIGNATURE = /\A\s*func\s*(?:\w+\s*)?\(\s*(\w+)\s+(\*?\w+\.(?:Context|Ctx))\s*\)\s*(?:error\s*)?\{\s*\z/
  DIRECT_CALL      = /\A\s*(?:_\s*=\s*|return\s+)?(\w+)\.(\w+)\(\s*"([^"\\\n]*)"\s*(?:,\s*("[^"\\\n]*"|\d+)\s*)?\)\s*;?\s*\z/

  private def direct_context_reads?(lines, endpoints, file, resolver, framework, middleware) : Bool
    return false unless lines.size >= 3 && lines.last.strip == "}"
    signature = lines.first.match(DIRECT_SIGNATURE) || return false
    return false unless framework_context_type?(signature[2], file, resolver, framework)
    receiver = signature[1]
    reads = Set({String, String}).new
    1.upto(lines.size - 2) do |i|
      line = lines[i]
      next if line.blank?
      # Echo and Fiber handlers returning error commonly end this way.
      next if i == lines.size - 2 && line.strip == "return nil"
      # Validate unrelated calls without allocating captures for each one.
      unless line.matches?(framework == :fiber ? FIBER_GATE : GoContextReads::GATE)
        return false unless line.matches?(DIRECT_CALL)
        next
      end
      call = line.match(DIRECT_CALL) || return false
      return false unless call[1] == receiver
      method = call[2]
      kind = accessor_kind(:context, method, framework) || next
      next unless accessor_arity?(framework, method, call[4]? ? 2 : 1)
      key = call[3]
      reads << {key, kind} unless key.empty?
    end
    reads.each { |name, kind| add_context_read(endpoints, framework, middleware, name, kind) }
    true
  end

  private def accessor_arity?(framework, method, count)
    if framework == :fiber
      count == 1 || (count == 2 && method != "FormFile")
    else
      count == (method.in?("DefaultQuery", "DefaultPostForm") ? 2 : 1)
    end
  end

  FIBER_PARSERS = %w[BodyParser QueryParser ReqHeaderParser ParamsParser CookieParser]

  private def context_read(node, source, ctx, framework) : (Tuple(String, String) | Array(Param))?
    if TS.node_type?(node, "index_expression")
      return if request_index_write?(node)
      operand = TS.field(node, "operand") || return
      kind = collection_kind(context_origin(operand, source, ctx, framework))
      key = TS.field(node, "index")
    else
      function = TS.field(node, "function") || return
      args = TS.field(node, "arguments") || return
      selector = context_selector(function, source, ctx) || return
      method = GoBinding.node_field(selector, "field", source)
      receiver = TS.field(selector, "operand") || return
      count = TS.named_arg_count(args)
      return if count == 0 && !method.in?("UserAgent", "Referer", "ContentType")
      origin = context_origin(receiver, source, ctx, framework)
      if count == 0
        if origin == :request || origin == :fast_header
          return {"User-Agent", "header"} if method == "UserAgent"
          return {"Referer", "header"} if method == "Referer"
        end
        if method == "ContentType" && (origin == :fast_header || (origin == :context && framework == :gin))
          return {"Content-Type", "header"}
        end
        return
      end
      key = TS.first_named_arg(args) || return
      if framework == :fiber && origin == :context && FIBER_PARSERS.includes?(method)
        return unless count == 1
        file = ctx.file || return
        dest = GoBinding.destination(TS.node_text(key, source), node, source, file, ctx.destinations)
        return GoBinding.params(method, "", dest, ctx.resolver.try(&.structs))
      end
      return unless accessor_arity?(origin == :context ? framework : :http, method, count)
      kind = accessor_kind(origin, method, framework)
    end
    return unless kind && key
    if name = request_key(key, source, ctx)
      {name, kind} unless name.empty?
    elsif TS.go_node_type(key).in?("identifier", "binary_expression", "parenthesized_expression")
      context_range_reads(key, kind, source, ctx)
    end
  end

  # Retry only an unresolved accessor key, without rescanning the whole
  # loop once per item. The request-key resolver follows local aliases and
  # concatenations and verifies that the binding is the same range clause.
  private def context_range_reads(key, kind, source, ctx) : Array(Param)?
    node = key
    while parent = TS.parent(node)
      case TS.go_node_type(parent)
      when "function_declaration", "method_declaration", "func_literal"
        break
      when "for_statement"
        unless TS.field(parent, "body").try(&.id) == node.id
          node = parent
          next
        end
        params = [] of Param
        each_range_literal(parent, source, ctx) do |_, loop_ctx|
          name = request_key(key, source, loop_ctx) || next
          params << Param.new(name, "", kind) unless name.empty?
        end
        return params unless params.empty?
      end
      node = parent
    end
    nil
  end

  # A method value captures its receiver at selection, not invocation.
  private def context_selector(node, source, ctx, depth = 0) : LibTreeSitter::TSNode?
    return if depth > 16
    node = TS.unwrap_expression(node)
    return node if TS.node_type?(node, "selector_expression")
    return unless TS.node_type?(node, "identifier")
    name = TS.node_text(node, source)
    # Only local declarations and parameters can hold a captured method.
    return unless ctx.scope.try(&.bindings.includes?(name))
    local = request_local(name, node, source, ctx) || return
    local.value.try { |value| context_selector(value, source, ctx, depth + 1) }
  end

  private def context_origin(node, source, ctx, framework, depth = 0) : Symbol?
    return if depth > 16
    node = TS.unwrap_expression(node)
    case TS.go_node_type(node)
    when "identifier"
      name = TS.node_text(node, source)
      local = request_local(name, node, source, ctx) || return
      if value = local.value
        return context_origin(value, source, ctx, framework, depth + 1)
      end
      return unless local.parameter
      file = ctx.file || return
      resolver = ctx.resolver || return
      return :context if framework_context_type?(local.type, file, resolver, framework)
      :request if http_request_type?(local.type, resolver, file)
    when "unary_expression"
      return unless GoBinding.node_field(node, "operator", source).in?("&", "*")
      operand = TS.field(node, "operand") || return
      context_origin(operand, source, ctx, framework, depth + 1)
    when "type_assertion_expression"
      # Echo handlers often narrow the interface to an embedding context.
      operand = TS.field(node, "operand") || return
      :context if context_origin(operand, source, ctx, framework, depth + 1) == :context
    when "selector_expression"
      receiver = TS.field(node, "operand") || return
      origin = context_origin(receiver, source, ctx, framework, depth + 1)
      field = GoBinding.node_field(node, "field", source)
      return :request if origin == :context && framework == :gin && field == "Request"
      return :fast_request if origin == :fast_context && field == "Request"
      return :fast_header if origin == :fast_request && field == "Header"
      return :multipart_fields if origin == :multipart && field.in?("File", "Value")
      return unless origin == :request
      case field
      when "MultipartForm" then :multipart
      when "Header"        then :header
      when "URL"           then :url
      when "PostForm"      then :form
      when "Form"          then :form_value
      end
    when "call_expression"
      function = TS.field(node, "function") || return
      selector = context_selector(function, source, ctx) || return
      receiver = TS.field(selector, "operand") || return
      args = TS.field(node, "arguments") || return
      method = GoBinding.node_field(selector, "field", source)
      origin = context_origin(receiver, source, ctx, framework, depth + 1)
      if origin == :request && method.in?("WithContext", "Clone")
        return :request if TS.named_arg_count(args) == 1
      end
      return unless TS.named_arg_count(args) == 0
      case origin
      when :context
        return :multipart if method == "MultipartForm"
        return :context if framework == :gin && method == "Copy"
        if framework == :fiber
          return :fast_request if method == "Request"
          return :fast_context if method == "RequestCtx"
          return :query if method == "Queries"
          return :header if method == "GetReqHeaders"
          return :path if method == "AllParams"
        end
        return unless framework == :echo
        return :request if method == "Request"
        :query if method == "QueryParams"
      when :fast_context, :fast_request
        return :fast_uri if method == "URI"
        return :fast_form if method == "PostArgs"
        :fast_query if origin == :fast_context && method == "QueryArgs"
      when :fast_uri
        :fast_query if method == "QueryArgs"
      when :url
        :query if method == "Query"
      when :header
        :header if method == "Clone"
      end
    end
  end

  private def fiber_package?(path) : Bool
    path.matches?(%r{\Agithub.com/gofiber/fiber(?:/v[23])?\z})
  end

  private def echo_package?(path) : Bool
    path == "github.com/labstack/echo" || path.matches?(%r{\Agithub.com/labstack/echo/v\d+\z})
  end

  private def framework_context_type?(type, file, resolver, framework, depth = 0) : Bool
    return false if depth > 4
    qualifier, _, name = type.lchop('*').strip.rpartition('.')
    if name == (framework == :fiber ? "Ctx" : "Context") && !qualifier.empty?
      path = resolver.aliases(file)[qualifier]?
      return qualifier == framework.to_s unless path
      return path == "github.com/gin-gonic/gin" if framework == :gin
      return fiber_package?(path) if framework == :fiber
      return echo_package?(path)
    end
    if target = resolver.structs.alias_target(type, file)
      return framework_context_type?(target[1], target[0], resolver, framework, depth + 1)
    end
    decl = resolver.structs.declaration(type, file) || return false
    decl[1].any? { |field| field.embedded && framework_context_type?(field.type, decl[0], resolver, framework, depth + 1) }
  end

  private def collection_kind(origin) : String?
    case origin
    when :path                    then "path"
    when :header                  then "header"
    when :query                   then "query"
    when :form, :multipart_fields then "form"
    when :form_value              then "form_value"
    end
  end

  private def accessor_kind(origin, method, framework) : String?
    case origin
    when :fast_query, :fast_form
      return unless method.in?("Peek", "PeekMulti", "Has")
      origin == :fast_query ? "query" : "form"
    when :fast_header
      return "cookie" if method == "Cookie"
      "header" if method.in?("Peek", "PeekAll")
    when :query, :form, :form_value
      collection_kind(origin) if method.in?("Get", "Has")
    when :header
      "header" if method.in?("Get", "Values")
    when :request
      case method
      when "Cookie", "CookiesNamed"    then "cookie"
      when "PathValue"                 then "path"
      when "FormValue"                 then "form_value"
      when "PostFormValue", "FormFile" then "form"
      end
    when :context
      if framework == :fiber
        return case method
        when "Get"                                          then "header"
        when "Cookies"                                      then "cookie"
        when "Params", "ParamsInt"                          then "path"
        when "FormValue", "FormFile"                        then "form"
        when "Query", "QueryInt", "QueryFloat", "QueryBool" then "query"
        end
      end
      return "cookie" if method == "Cookie"
      return "path" if method == "Param"
      return "form" if method == "FormFile"
      if framework == :echo
        return "query" if method == "QueryParam"
        "form_value" if method == "FormValue"
      else
        case method
        when "GetHeader"
          "header"
        when "DefaultQuery", "Query", "GetQuery", "QueryArray", "GetQueryArray", "QueryMap", "GetQueryMap"
          "query"
        when "DefaultPostForm", "PostForm", "GetPostForm", "PostFormArray", "GetPostFormArray", "PostFormMap", "GetPostFormMap"
          "form"
        end
      end
    end
  end
end
