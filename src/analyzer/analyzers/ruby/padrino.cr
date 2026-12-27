require "../../engines/ruby_engine"
require "../../../miniparsers/padrino_route_extractor"
require "../../../miniparsers/ruby_request_extractor"

module Analyzer::Ruby
  class Padrino < RubyEngine
    analyzer_for "ruby_padrino"

    RESERVED_PARAMS = Set{"splat", "captures"}

    def analyze
      include_callee = callees_needed?
      mounts = build_mount_prefixes
      parallel_file_scan do |path|
        next if ruby_non_production_path?(path)
        source = read_file_content(path)
        next unless Noir::RubyRouteExtractor.candidate?(source)
        next if rails_router_source?(source) || hanami_router_source?(source)
        Noir::PadrinoRouteExtractor.extract(source).each do |route|
          mount = lookup_mount_prefix(mounts, route.app)
          url = mount.empty? ? route.path : "#{mount}#{route.path == "/" ? "" : route.path}"
          params = Noir::RubyRequestExtractor.extract(route.body, shadowed: route.parameters, body_request: "request").compact_map do |param|
            next if param.type == "query" && RESERVED_PARAMS.includes?(param.name)
            Param.new(param.name, "", param.type)
          end
          endpoint = Endpoint.new(url, route.method, params, Details.new(PathInfo.new(path, route.line)))
          if include_callee
            callees = Noir::RubyCalleeExtractor.callees_for_body(route.body, path, route.body_line)
            attach_ruby_callees(endpoint, callees)
          end
          @result << endpoint
        end
      end
      @result
    end

    private def build_mount_prefixes : Hash(String, String)
      prefixes = {} of String => String
      get_files_by_extensions(RUBY_SOURCE_EXTENSIONS).each do |path|
        next if ruby_non_production_path?(path)
        source = read_file_content(path)
        next unless source.includes?("Padrino") && source.includes?("mount")
        Noir::PadrinoRouteExtractor.mounts(source).each do |mount|
          mount.keys.each { |key| prefixes[key] ||= mount.prefix unless key.empty? }
        end
      end
      prefixes
    end

    private def lookup_mount_prefix(mount_prefixes : Hash(String, String), key : String) : String
      parts = key.split("::")
      candidates = parts.size > 1 ? [key, parts.first, parts.last] : [key]
      candidates.each do |candidate|
        if prefix = mount_prefixes[candidate]?
          return prefix
        end
      end
      ""
    end
  end
end
