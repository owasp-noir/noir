require "../../engines/python_engine"
require "./starlette_endpoint_support"
require "../../../miniparsers/python_registration_extractor"

module Analyzer::Python
  class Starlette < PythonEngine
    include StarletteEndpointSupport
    analyzer_for "python_starlette"

    alias Syntax = Noir::PythonSourceIndex
    alias Symbols = Hash(::String, Tuple(::String, ::String))
    private record Route, owner : ::String, path : ::String, row : Int32, url : ::String, handler : ::String?,
      verbs : Array(::String), ws : Bool, static : Bool = false

    @edges = [] of Tuple(::String, ::String, ::String)
    @registrations = [] of Route
    @prefixes = {} of ::String => Array(::String)
    @symbols = {} of ::String => Symbols
    @sources = {} of ::String => ::String
    @lines = {} of ::String => Array(::String)
    @classes = {} of ::String => Hash(::String, Int32)
    @functions = {} of ::String => Hash(::String, Int32)
    @syntax = {} of ::String => Syntax

    def analyze
      each_python_source do |path, base|
        source = read_file_content(path)
        next unless source.includes?("starlette") || (source.includes?("fastapi") && (source.includes?("include_router") || source.includes?(".mount")))
        @sources[path] = source
        @symbols[path] = Noir::ImportGraph::Python.find_imported_symbols(base, path, source)
        collect(path, source)
      end
      children = @edges.map(&.[2]).to_set
      @edges.each { |parent, _, _| @prefixes[parent] ||= [""] unless children.includes?(parent) }
      propagate_mount_prefixes(@prefixes, @edges) { |parent, child| normalize_route_prefix(parent, child) }
      @registrations.each { |registration| emit_route(registration) }
      result
    end

    private def normalize_route_prefix(parent_prefix : ::String, child_prefix : ::String) : ::String
      full_prefix = "/#{parent_prefix}#{child_prefix}".gsub(/\/+/, "/")
      full_prefix == "/" ? "" : full_prefix
    end

    private def imported_symbol(symbols : Symbols, reference : ::String) : Tuple(::String, ::String)?
      if dot = reference.rindex('.')
        target = symbols[reference[0, dot]]? || return
        target[1].empty? ? {target[0], reference[(dot + 1)..]} : nil
      else
        target = symbols[reference]? || return
        target[1].empty? ? nil : target
      end
    end

    # An inline list belongs to its enclosing call. A named list or app
    # belongs to the file declaring it, including across import aliases.
    private def collect(path : ::String, source : ::String)
      syntax = @syntax[path] ||= Syntax.parse(source)
      apps = syntax.calls.compact_map { |call| call.binding if call.name.in?("Starlette", "Router") }.to_set
      starlette = source.includes?("starlette")
      fastapi = syntax.imports.any? { |item| item.target.partition('.').first == "fastapi" }
      parents = if fastapi
                  Noir::PythonRegistrationExtractor.instances(syntax, %w[FastAPI APIRouter], "fastapi", "FastAPI").map(&.name).to_set
                end
      local = syntax.assignments.map(&.name).to_set
      owners = {} of Int32 => ::String
      inline_apps = {} of Int32 => ::String
      syntax.calls.each_with_index do |call, index|
        owner = call.parent.try { |parent| owners[parent]? } || "#{path}\0#{call.container}"
        # A FastAPI-only parent file contributes inclusion edges. The
        # actual Starlette routes may be declared in an imported module.
        unless starlette
          next unless parents.try(&.includes?(call.receiver))
          # Only link references here. StaticFiles and inline applications
          # in FastAPI-only modules belong to their declaring analyzer.
          if call.name == "mount"
            child = call.argument(1, "app") || next
            next unless child.kind.in?("identifier", "attribute")
          elsif call.name != "include_router"
            next
          end
        end
        case call.name
        when "include_router"
          next unless parents.try(&.includes?(call.receiver))
          target = call.argument(0, "router") || next
          next unless target.kind.in?("identifier", "attribute")
          prefix = call.args.find(&.keyword.==("prefix"))
          url = prefix ? (prefix.literal || next) : ""
          @edges << {"#{path}\0#{call.receiver}", url, resolve_node(path, target.value, local)}
        when "Starlette", "Router", "APIRouter", "FastAPI"
          next if call.name.in?("APIRouter", "FastAPI") && !fastapi
          node = "#{path}\0#{call.binding || "@#{call.start_byte}"}"
          # A Router or Starlette instance constructed in Mount's app
          # argument is itself the mounted child. Keep middleware and
          # other calls nested in the same Mount out of that edge.
          if (parent = call.parent) && (target = inline_apps[parent]?) && target == source.byte_slice(call.start_byte...call.end_byte)
            node = owner
          end
          owners[index] = node
          routes = call.name == "Router" ? call.argument(0, "routes") : call.args.find(&.keyword.==("routes"))
          if routes && routes.kind.in?("identifier", "attribute")
            @edges << {node, "", resolve_node(path, routes.value, local)}
          end
        when "Mount", "mount", "asgi"
          url = call.argument(0, "path").try(&.literal) || next
          mount_index = index
          if call.name == "asgi"
            # In Litestar's asgi(...)(app) the two calls start at the
            # same byte, and the outer call owns the mounted app.
            next unless call.keyword("is_mount") == "True" && (parent = call.parent)
            wrapper = syntax.calls[parent]
            next unless wrapper.start_byte == call.start_byte && wrapper.args.size == 1
            next unless syntax.imports.any? { |item| item.target == "litestar.asgi" && item.name == call.callee }
            mount_index = parent
            target = wrapper.args.first
          else
            owner = "#{path}\0#{call.receiver}" if call.name == "mount"
            target = call.args.find(&.keyword.==("routes")) || call.argument(1, "app") || next
          end
          if target.kind == "call" && target.reference.try(&.ends_with?("StaticFiles"))
            @registrations << Route.new(owner, path, call.row, url, nil, ["GET"], false, true)
          elsif target.kind.in?("identifier", "attribute")
            @edges << {owner, url, resolve_node(path, target.value, local)}
          else
            nested = "#{path}\0@#{call.start_byte}"
            inline_apps[mount_index] = target.value if target.kind == "call"
            owners[mount_index] = nested
            @edges << {owner, url, nested}
          end
        when "Route", "WebSocketRoute", "add_route", "add_websocket_route"
          if call.name.starts_with?("add_")
            receiver = call.receiver.rchop(".router")
            next unless apps.includes?(receiver) || receiver.in?("app", "router")
            owner = "#{path}\0#{receiver}"
          end
          url = call.argument(0, "path").try(&.literal) || next
          handler = call.argument(1, "endpoint").try(&.reference)
          ws = call.name.in?("WebSocketRoute", "add_websocket_route")
          @registrations << Route.new(owner, path, call.row, url, handler, call.methods, ws)
        end
      end
    end

    private def resolve_node(path : ::String, target : ::String, local : Set(::String)) : ::String
      if !local.includes?(target) && (decl = imported_symbol(@symbols[path], target))
        "#{decl[0]}\0#{decl[1]}"
      else
        "#{path}\0#{target}"
      end
    end

    private def emit_route(route : Route)
      contexts = handler_contexts(route)
      methods = route.ws ? ["GET"] : route.verbs
      methods = contexts.keys.reject(&.empty?) if methods.empty?
      methods = ["GET"] if methods.empty?
      (@prefixes[route.owner]? || [""]).each do |prefix|
        url = normalize_route_url(prefix, route.url)
        url = static_route_path(url) if route.static
        methods.each do |method|
          params = extract_path_params(prefix + route.url)
          context = contexts[method]? || contexts[""]?
          context.try(&.first.each { |param| add_unique(params, param) })
          endpoint = Endpoint.new(url, method, params, Details.new(PathInfo.new(route.path, route.row + 1)))
          endpoint.protocol = "ws" if route.ws
          context.try(&.last.each { |callee| endpoint.push_callee(callee) })
          result << endpoint
        end
      end
    end

    private def handler_contexts(route : Route) : Hash(::String, Tuple(Array(Param), Array(Callee)))
      contexts = {} of ::String => Tuple(Array(Param), Array(Callee))
      ref = route.handler || return contexts
      path, name = imported_symbol(@symbols[route.path], ref) || {route.path, ref}
      return contexts unless @sources.has_key?(path) || File.file?(path)
      source = @sources[path] ||= read_file_content(path)
      lines = @lines[path] ||= source.lines
      syntax = @syntax[path] ||= Syntax.parse(source)
      classes = @classes[path] ||= syntax.classes.to_h { |klass| {klass.name, klass.row} }
      functions = @functions[path] ||= syntax.functions.to_h { |function| {function.name, function.row} }
      if klass = classes[name]?
        members = syntax.methods_by_scope[klass]? || return contexts
      elsif row = functions[name]?
        members = [syntax.function_rows[row]]
      else
        return contexts
      end
      members.each do |member|
        if klass
          if route.ws
            next unless member.name.in?("on_connect", "on_receive", "on_disconnect")
          else
            next unless HTTP_METHODS.includes?(member.name)
          end
        end
        request = member.params.find { |arg| !arg.name.in?("self", "cls") }.try(&.name).to_s
        params, callees = starlette_handler_context(lines, member.row, request, path, definition_base_path: python_base_path_for(path), source: source)
        key = klass && !route.ws ? member.name.upcase : ""
        current = contexts[key] ||= {[] of Param, [] of Callee}
        current.first.concat(params)
        current.last.concat(callees)
      end
      contexts
    end
  end
end
