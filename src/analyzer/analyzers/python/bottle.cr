require "../../../miniparsers/python_request_fields"
require "../../engines/python_engine"
require "./python_helper"

module Analyzer::Python
  class Bottle < PythonEngine
    analyzer_for "python_bottle"

    BARE_DECORATORS = %w[route get post put delete patch head options]
    GETTERS         = {"get_cookie" => "cookie", "get_header" => "header"}
    DICT_ACCESSORS  = {
      "query"   => "query",
      "GET"     => "query",
      "params"  => "query",
      "forms"   => "form",
      "POST"    => "form",
      "files"   => "form",
      "json"    => "json",
      "headers" => "header",
      "cookies" => "cookie",
    }

    def analyze
      parallel_python_sources do |path, base|
        source = read_file_content(path)
        next unless source.includes?("bottle")
        lines = source.lines
        syntax = Noir::PythonSourceIndex.parse(source)
        routers = collect_router_prefixes(syntax)
        functions = syntax.functions.to_h { |decl| {decl.name, decl.row} }
        Noir::TreeSitterPythonRouteExtractor.extract_decorations(source).each do |deco|
          next unless syntax.function_rows.has_key?(deco.def_line)
          (routers[deco.router_name]? || [""]).each do |prefix|
            deco.paths.each do |route|
              process_route_at_def(path, lines, deco.decorator_line, Helper.normalized_join(prefix, route),
                deco.methods, deco.def_line, definition_base_path: base, source: source)
            end
          end
        end

        syntax.calls.each do |call|
          if row = call.definition_row
            next unless BARE_DECORATORS.includes?(call.callee)
          else
            next if call.name != "route" || call.receiver.empty?
            callback = call.argument(2, "callback").try(&.reference) || next
            row = functions[callback]? || next
          end
          route = call.argument(0, "path") || call.argument(0, "rule") || call.argument(0, "uri") || next
          paths = route.strings || [route.literal].compact
          methods = call.name == "route" ? route_methods(call) : [call.name.upcase]
          (routers[call.receiver]? || [""]).each do |prefix|
            paths.each do |value|
              process_route_at_def(path, lines, call.row, Helper.normalized_join(prefix, value),
                methods, row, definition_base_path: base, source: source)
            end
          end
        end
      end
      result
    end

    private def route_methods(call : Noir::PythonSourceIndex::Call) : Array(String)
      arg = call.argument(1, "method") || call.argument(1, "methods")
      return ["GET"] unless arg
      methods = (arg.strings || [arg.literal].compact).map(&.upcase).uniq!
      methods.empty? ? ["GET"] : methods
    end

    private def collect_router_prefixes(syntax : Noir::PythonSourceIndex) : Hash(String, Array(String))
      prefixes = {"app" => [""]}
      edges = [] of Tuple(String, String, String)
      syntax.calls.each do |call|
        if call.name == "Bottle"
          call.binding.try { |name| prefixes[name] ||= [""] }
        elsif call.name == "mount"
          prefix = call.argument(0, "prefix").try(&.literal) || next
          child = call.argument(1, "app").try(&.reference) || next
          edges << {call.receiver, prefix, child}
        end
      end
      edges.each { |_, _, child| prefixes[child] = [] of String }
      propagate_mount_prefixes(prefixes, edges) { |parent, child| Helper.normalized_join(parent, child) }
      prefixes
    end

    private def process_route_at_def(path : String,
                                     lines : Array(String),
                                     line_index : Int32,
                                     route_path : String,
                                     methods : Array(String),
                                     def_index : Int32,
                                     *,
                                     definition_base_path : String,
                                     source : String)
      function = python_syntax(lines).function_rows[def_index]? || return
      function_body = function.body

      request_params = extract_request_params(function_body)

      # Preserve path parameters from `<name>` or `<name:filter>` syntax as path params.
      path_params = [] of Param
      route_path.scan(/<(\w+)(?::[^>]+)?>/) do |match|
        path_params << Param.new(match[1], "", "path")
      end

      handler_callees = build_callees_from(
        function_body,
        function.body_row,
        path,
        definition_base_path: definition_base_path,
        source: source
      )

      details = Details.new(PathInfo.new(path, line_index + 1))
      handler = handler_at(lines, def_index, path)
      methods.each do |method|
        endpoint = Endpoint.new(route_path, method, details)
        endpoint.handler = handler
        path_params.each { |p| endpoint.push_param(p) }
        # One handler serving several verbs: a body is only read on the ones
        # that can carry it.
        method_params = methods.size > 1 ? get_filtered_params(method, request_params) : request_params
        method_params.each { |p| endpoint.push_param(p) }
        handler_callees.each { |c| endpoint.push_callee(c) }
        result << endpoint
      end
    end

    private def extract_request_params(body : String) : Array(Param)
      fields = Noir::PythonRequestFields.extract(body, "request", DICT_ACCESSORS, GETTERS)
      Noir::PythonSourceIndex.parse(body).attributes.each do |attr|
        next if attr.invoked
        receiver, _, accessor = attr.receiver.rpartition('.')
        next unless receiver == "request" || receiver.ends_with?(".request")
        type = DICT_ACCESSORS[accessor]? || next
        fields << {attr.name, type}
      end
      fields.uniq.map { |name, type| Param.new(name, "", type) }
    end
  end
end
