# Gin and Echo hand us the selected registration arguments or the body of
# a named handler. Resolve the receiver at the use site before interpreting
# methods like Query, Get and Cookie as reads from the incoming request.
module Noir::GoRequestParamExtractor
  alias TS = Noir::TreeSitter

  def apply_context_reads(lines, endpoints, file, resolver, middleware = false)
    return if endpoints.empty? || lines.none?(&.matches?(GoContextReads::GATE))
    framework = resolver.framework == "gin" ? :gin : :echo
    # Synthetic library reads and individual builder lines have no signature.
    unless lines.any?(&.includes?("func"))
      return GoContextReads.apply(lines, endpoints, framework, middleware)
    end

    return if direct_context_reads?(lines, endpoints, file, resolver, framework, middleware)

    text = lines.size == 1 ? lines.first : lines.join("\n")
    seen = Set({String, String}).new
    resolver.with_binding_tree(text, file) do |root, source|
      # Multiple handler arguments can contain separate function literals.
      # Walk the complete fragment, keeping each lookup in its lexical block.
      scope = read_scope(root, source, nil, index_parameters: true)
      ctx = Context.new(resolver, file, lines, resolver.constants(File.dirname(file)), scope: scope)
      TS.walk(root) do |node|
        type = TS.go_node_type(node)
        next unless type == "call_expression" || type == "index_expression"
        next unless read = context_read(node, source, ctx, framework)
        next unless seen.add?(read)
        GoContextReads.add(endpoints, framework, middleware, read[0], read[1])
      end
    end
  end

  # Avoid reparsing a handler made entirely of literal calls. No line can
  # introduce a binding or a nested expression. Commit the reads only after
  # validating the whole fragment, including its receiver and import.
  DIRECT_SIGNATURE = /\A\s*func\s*(?:\w+\s*)?\(\s*(\w+)\s+(\*?\w+\.Context)\s*\)\s*(?:error\s*)?\{\s*\z/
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
      # Validate unrelated calls without allocating captures for each one.
      unless line.matches?(GoContextReads::GATE)
        return false unless line.matches?(DIRECT_CALL)
        next
      end
      call = line.match(DIRECT_CALL) || return false
      return false unless call[1] == receiver
      method = call[2]
      kind = accessor_kind(:context, method, framework) || next
      next unless method.in?("DefaultQuery", "DefaultPostForm") == !call[4]?.nil?
      key = call[3]
      reads << {key, kind} unless key.empty?
    end
    reads.each { |name, kind| GoContextReads.add(endpoints, framework, middleware, name, kind) }
    true
  end

  private def context_read(node, source, ctx, framework) : Tuple(String, String)?
    if TS.node_type?(node, "index_expression")
      return if request_index_write?(node)
      operand = TS.field(node, "operand") || return
      kind = collection_kind(context_origin(operand, source, ctx, framework))
      key = TS.field(node, "index")
    else
      function = TS.field(node, "function") || return
      args = TS.field(node, "arguments") || return
      key = TS.first_named_arg(args) || return
      selector = context_selector(function, source, ctx) || return
      method = GoBinding.node_field(selector, "field", source)
      count = method.in?("DefaultQuery", "DefaultPostForm") ? 2 : 1
      return unless TS.named_arg_count(args) == count
      receiver = TS.field(selector, "operand") || return
      kind = accessor_kind(context_origin(receiver, source, ctx, framework), method, framework)
    end
    return unless kind && key
    name = request_key(key, source, ctx) || return
    {name, kind} unless name.empty?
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
    when "type_assertion_expression"
      # Echo handlers often narrow the interface to an embedding context.
      operand = TS.field(node, "operand") || return
      :context if context_origin(operand, source, ctx, framework, depth + 1) == :context
    when "selector_expression"
      receiver = TS.field(node, "operand") || return
      origin = context_origin(receiver, source, ctx, framework, depth + 1)
      field = GoBinding.node_field(node, "field", source)
      return :request if origin == :context && framework == :gin && field == "Request"
      return unless origin == :request
      case field
      when "Header"   then :header
      when "URL"      then :url
      when "PostForm" then :form
      when "Form"     then :form_value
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
        return :context if framework == :gin && method == "Copy"
        return unless framework == :echo
        return :request if method == "Request"
        :query if method == "QueryParams"
      when :url
        :query if method == "Query"
      when :header
        :header if method == "Clone"
      end
    end
  end

  private def echo_package?(path) : Bool
    path == "github.com/labstack/echo" || path.matches?(%r{\Agithub.com/labstack/echo/v\d+\z})
  end

  private def framework_context_type?(type, file, resolver, framework, depth = 0) : Bool
    return false if depth > 4
    qualifier, _, name = type.lchop('*').strip.rpartition('.')
    if name == "Context" && !qualifier.empty?
      path = resolver.aliases(file)[qualifier]?
      return qualifier == framework.to_s unless path
      return path == "github.com/gin-gonic/gin" if framework == :gin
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
    when :header     then "header"
    when :query      then "query"
    when :form       then "form"
    when :form_value then "form_value"
    end
  end

  private def accessor_kind(origin, method, framework) : String?
    case origin
    when :query, :form, :form_value
      collection_kind(origin) if method.in?("Get", "Has")
    when :header
      "header" if method.in?("Get", "Values")
    when :request
      case method
      when "Cookie"                    then "cookie"
      when "PathValue"                 then "path"
      when "FormValue"                 then "form_value"
      when "PostFormValue", "FormFile" then "form"
      end
    when :context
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
