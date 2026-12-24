require "../../engines/ruby_engine"
require "../../../miniparsers/hanami_route_extractor"
require "../../../miniparsers/hanami_action_extractor"

module Analyzer::Ruby
  class Hanami < RubyEngine
    analyzer_for "ruby_hanami"

    def analyze
      include_callee = callees_needed?
      framework_roots = discover_framework_roots("config/routes.rb")
      framework_roots = base_paths if framework_roots.empty?
      framework_roots.each do |framework_root|
        path = "#{framework_root}/config/routes.rb"
        next unless CodeLocator.instance.source_file?(path)
        next if rails_router_file?(path)
        Noir::HanamiRouteExtractor.extract(read_file_content(path)).each do |route|
          endpoint = Endpoint.new(route.path, route.method, Details.new(PathInfo.new(path, route.line)))
          if target = route.target
            action_path = find_action_path(target, framework_root, route.slice)
            scan_action_file(endpoint, action_path, include_callee) unless action_path.empty?
          end
          @result << endpoint
        end
      end
      @result
    end

    def scan_action_file(endpoint : Endpoint, action_path : String, include_callee : Bool = false)
      return unless CodeLocator.instance.source_file?(action_path)
      action = Noir::HanamiActionExtractor.extract(read_file_content(action_path))
      declared_type = endpoint.method.in?("GET", "HEAD", "DELETE") ? "query" : "json"
      action.declared.each { |name| endpoint.push_param(Param.new(name, "", declared_type)) }
      action.reads.each do |read|
        next if read.type == "query" && endpoint.params.any?(&.name.==(read.name))
        endpoint.push_param(Param.new(read.name, "", read.type))
      end
      if include_callee
        action.bodies.each do |body|
          callees = Noir::RubyCalleeExtractor.callees_for_body(body.source, action_path, body.line)
          attach_ruby_callees(endpoint, callees)
        end
      end
    end

    private def find_action_path(target : String, framework_root : String, slice : String?) : String
      action = normalize_action_target(target)
      candidates = [] of String

      # A slice's routes resolve inside that slice only; falling back to the
      # app's same-named action handed the slice route the app's params.
      if slice
        candidates << "#{framework_root}/slices/#{slice}/actions/#{action}.rb"
        candidates << "#{framework_root}/slices/#{slice}/lib/actions/#{action}.rb"
        candidates << "#{framework_root}/slices/#{slice}/controllers/#{action}.rb"
        candidates << "#{framework_root}/apps/#{slice}/controllers/#{action}.rb"
      else
        candidates << "#{framework_root}/app/actions/#{action}.rb"
        candidates << "#{framework_root}/app/controllers/#{action}.rb"
        candidates << "#{framework_root}/actions/#{action}.rb"
        candidates << "#{framework_root}/controllers/#{action}.rb"
        candidates << "#{framework_root}/lib/actions/#{action}.rb"
      end

      candidates.find { |path| CodeLocator.instance.source_file?(path) } || ""
    end

    private def normalize_action_target(target : String) : String
      target.gsub("::", "/").gsub("#", "/").gsub(".", "/")
    end
  end
end
