require "../../../miniparsers/python_request_fields"
require "../../engines/python_engine"
require "./python_helper"

module Analyzer::Python
  class Sanic < PythonEngine
    analyzer_for "python_sanic"

    alias Syntax = Noir::PythonSourceIndex
    alias Router = Tuple(::String, ::String)
    private record Route, file : ::String, row : Int32, receiver : ::String, uri : ::String,
      methods : Array(::String), websocket : Bool, version : ::String?, handler_file : ::String, handler : Int32?

    REQUEST_FIELDS = {"args" => "query", "form" => "form", "files" => "form", "json" => "json",
                      "cookies" => "cookie", "headers" => "header"}
    @sources = {} of ::String => ::String
    @lines = {} of ::String => Array(::String)
    @syntax = {} of ::String => Syntax
    @mounts = {} of Router => Array(::String)
    @groups = {} of Router => ::String
    @versions = {} of Router => ::String
    @prefixes = {} of Router => ::String

    def analyze
      routes = [] of Route
      each_python_source do |path, base|
        source = @sources[path] ||= read_file_content(path)
        next unless source.includes?("sanic")
        syntax = @syntax[path] ||= Syntax.parse(source)
        declarations, blueprints = Noir::TreeSitterPythonRouteExtractor.extract_decorations_and_blueprints(
          source, ["sanic"], extra_attributes: {"websocket" => "GET"})
        blueprints.each { |bp| @prefixes[{path, bp.name}] = bp.prefix }
        decorators = {} of Int32 => Syntax::Call
        handlers = syntax.functions.to_h { |decl| {decl.name, decl.row} }
        classes = syntax.classes.to_h { |decl| {decl.name, decl.row} }
        syntax.calls.each do |call|
          if call.definition_row
            decorators[call.row] = call
          elsif call.name.in?("add_route", "add_websocket_route", "static")
            collect_route(routes, path, base, call, handlers, classes)
          else
            collect_blueprint(call, base)
          end
        end
        declarations.each do |decl|
          version = decorators[decl.decorator_line]?.try { |call| route_version(call) }
          decl.paths.each do |url|
            routes << Route.new(path, decl.decorator_line, decl.router_name, url, decl.methods,
              decl.attribute_name == "websocket", version, path, decl.def_line)
          end
        end
      end
      routes.each { |route| emit_route(route) }
      result
    end

    private def route_version(call : Syntax::Call) : ::String?
      arg = call.args.find(&.keyword.==("version")) || return
      arg.literal || (arg.value if arg.kind == "integer")
    end

    private def collect_blueprint(call : Syntax::Call, base : ::String) : Nil
      if call.name == "blueprint"
        name = call.argument(0, "blueprint").try(&.reference) || return
        prefix = call.args.find(&.keyword.==("url_prefix")).try(&.literal).to_s
        mounts = @mounts[{base, name}] ||= [] of ::String
        mounts << prefix unless mounts.includes?(prefix)
      elsif call.name == "group" && call.receiver.ends_with?("Blueprint")
        prefix = call.args.find(&.keyword.==("url_prefix")).try(&.literal).to_s
        version = route_version(call)
        call.args.each do |arg|
          next unless arg.keyword.nil? && arg.kind == "identifier"
          @groups[{base, arg.value}] = prefix
          @versions[{base, arg.value}] ||= version if version
        end
      elsif call.name.ends_with?("Blueprint") && (name = call.binding) && (version = route_version(call))
        @versions[{base, name}] ||= version
      end
    end

    private def collect_route(routes : Array(Route), path : ::String, base : ::String, call : Syntax::Call,
                              handlers : Hash(::String, Int32), classes : Hash(::String, Int32)) : Nil
      return if call.receiver.empty?
      index = call.name == "static" ? 0 : 1
      uri = call.argument(index, "uri") || call.argument(index, "path") || call.argument(index, "uri_template") || return
      url = uri.literal || return
      version = route_version(call)
      if call.name == "static"
        routes << Route.new(path, call.row, call.receiver, url, ["GET"], false, version, path, nil)
        return
      end
      name = call.argument(0, "handler").try(&.reference) || return
      methods = call.methods
      syntax = @syntax[path]
      if name.ends_with?(".as_view")
        klass = classes[name.rchop(".as_view")]? || return
        syntax.methods_by_scope[klass]?.try &.each do |member|
          next unless HTTP_METHODS.includes?(member.name)
          verb = member.name.upcase
          next unless methods.empty? || methods.includes?(verb)
          routes << Route.new(path, call.row, call.receiver, url, [verb], false, version, path, member.row)
        end
        return
      end
      file = path
      handler = handlers[name]?
      if name.starts_with?("self.") && (scope = call.scope) && (owner = syntax.function_rows[scope]?.try(&.scope))
        handler = syntax.methods_by_scope[owner]?.try(&.find(&.name.==(name.lchop("self.")))).try(&.row)
      end
      unless handler
        imports = find_imported_modules(base, path, @sources[path])
        file, target = resolve_external_handler(name, path, imports) || return
        return unless File.exists?(file)
        source = @sources[file] ||= read_file_content(file)
        external = @syntax[file] ||= Syntax.parse(source)
        handler = external.functions.find(&.name.==(target)).try(&.row) || return
      end
      methods = ["GET"] if methods.empty?
      routes << Route.new(path, call.row, call.receiver, url, methods, call.name == "add_websocket_route", version, file, handler)
    end

    private def emit_route(route : Route) : Nil
      base = python_base_path_for(route.file)
      key = {base, route.receiver}
      own = @prefixes[{route.file, route.receiver}]? || ""
      version = route.version || @versions[key]?
      params = [] of Param
      callees = [] of Callee
      if row = route.handler
        function = @syntax[route.handler_file].function_rows[row]? || return
        source = @sources[route.handler_file]
        lines = @lines[route.handler_file] ||= source.lines
        handler = handler_at(lines, row, route.handler_file)
        params = Noir::PythonRequestFields.extract(function.body, "request", REQUEST_FIELDS).map { |name, type| Param.new(name, "", type) }
        callees = build_callees_from(function.body, function.body_row, route.handler_file, definition_base_path: base, source: source)
      end
      (@mounts[key]? || [""]).each do |mount|
        prefix = Helper.normalized_join(@groups[key]? || "", Helper.normalized_join(mount, own))
        prefix = Helper.normalized_join("/v#{version}", prefix) if version
        url = Helper.normalized_join(prefix, route.uri)
        url = route.handler ? Noir::URLPath.normalize(url, Noir::URLPath::ANGLE_NAME_TYPED, rooted: false) : static_route_path(url)
        route.methods.each do |method|
          endpoint = Endpoint.new(url, method, get_filtered_params(method, params.dup), Details.new(PathInfo.new(route.file, route.row + 1)))
          endpoint.protocol = "ws" if route.websocket
          endpoint.handler = handler
          callees.each { |callee| endpoint.push_callee(callee) }
          result << endpoint
        end
      end
    end

    private def static_route_path(path : ::String) : ::String
      normalized = Helper.normalize_path(path).rchop("/")
      "#{normalized}/*"
    end
  end
end
