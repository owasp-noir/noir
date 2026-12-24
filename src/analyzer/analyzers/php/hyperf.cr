require "../../../miniparsers/php_route_extractor"
require "../../engines/php_engine"

module Analyzer::Php
  class Hyperf < PhpEngine
    analyzer_for "php_hyperf"

    HTTP_MAPPING_ATTRIBUTES = {
      "GetMapping"     => "GET",
      "PostMapping"    => "POST",
      "PutMapping"     => "PUT",
      "PatchMapping"   => "PATCH",
      "DeleteMapping"  => "DELETE",
      "OptionsMapping" => "OPTIONS",
      "HeadMapping"    => "HEAD",
    }

    VERBS            = %w[GET POST PUT PATCH DELETE OPTIONS HEAD ADDROUTE]
    PARAM_ATTRIBUTES = {"RequestParam" => "query", "Param" => "query", "RequestBody" => "form", "Header" => "header", "Cookie" => "cookie"}
    REQUEST_FIELDS   = {"input" => "query", "query" => "query", "post" => "form", "json" => "json", "header" => "header", "cookie" => "cookie", "file" => "file"}

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      return endpoints unless path.ends_with?(".php")
      content = read_file_content(path)
      return endpoints unless content.includes?("Router") || content.includes?("Mapping")
      extractor = Noir::PhpRouteExtractor.new(content)
      parser = extractor.parser
      offsets = Noir::CharOffsets.new(content)
      parser.declarations.each do |klass|
        controller = klass.attributes.find { |attr| attr.name.split('\\').last.in?("Controller", "AutoController") }
        prefix = controller.try { |attr| parser.attribute_call(attr) }.try { |call| parser.literal(call.argument(0, "prefix", "path")) }
        klass.children.each do |node|
          next unless node.kind.method?
          node.attributes.each do |attr|
            name = attr.name.split('\\').last
            next unless name == "RequestMapping" || HTTP_MAPPING_ATTRIBUTES.has_key?(name)
            call = parser.attribute_call(attr) || next
            route = parser.literal(call.argument(0, "path", "prefix")) || next
            methods = if name == "RequestMapping"
                        parser.strings(call.argument(1, "methods")).flat_map(&.split(',')).map(&.strip.upcase).reject(&.empty?)
                      else
                        [HTTP_MAPPING_ATTRIBUTES[name]]
                      end
            methods << "GET" if methods.empty?
            url = build_full_path(prefix.to_s, route)
            params = dedup_params(extract_brace_path_params(url) + request_params(parser, node))
            methods.each do |method|
              endpoint = Endpoint.new(url, method, params.dup, Details.new(PathInfo.new(path)))
              if callees_needed?
                attach_handler_callees(endpoint, parser.text(node.body), path, offsets.line(node.body.begin))
              end
              endpoints << endpoint
            end
          end
        end
      end
      extractor.routes("Router", VERBS, ROUTE_GROUP_MAX_DEPTH, "::").each do |route|
        prefix = route.prefixes.reduce("") { |parent, child| build_full_path(parent, child) }
        url = build_full_path(prefix, route.path)
        route.methods.each do |method|
          endpoints << Endpoint.new(url, method, dedup_params(extract_brace_path_params(url)), Details.new(PathInfo.new(path)))
        end
      end
      record_route_group_depth_skip(path) if extractor.truncated?
      endpoints
    end

    private def request_params(parser : Noir::PhpBlockParser, node : Noir::PhpBlockParser::Node) : Array(Param)
      params = [] of Param
      parser.attributes.each do |attr|
        next unless node.head.try(&.includes?(attr.start)) || node.attributes.includes?(attr)
        type = PARAM_ATTRIBUTES[attr.name.split('\\').last]? || next
        call = parser.attribute_call(attr) || next
        key = parser.literal(call.argument(0, "name", "key")) || next
        params << Param.new(key, "", type)
      end
      parser.calls.each do |call|
        next unless node.body.includes?(call.start) && call.receiver == "$request"
        type = REQUEST_FIELDS[call.name]? || next
        key = parser.literal(call.argument(0, "key", "name")) || next
        params << Param.new(key, "", type)
      end
      params
    end
  end
end
