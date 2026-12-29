require "../../../models/analyzer"
require "./common"
require "../../../miniparsers/csharp_calls"

module Analyzer::CSharp
  # Surfaces ASP.NET Core SignalR real-time attack surface as `ws://`
  # endpoints. A SignalR `Hub` subclass exposes public methods the client
  # invokes over a long-lived connection; `MapHub<T>("/path")` mounts the
  # hub at a route. Each callable hub method becomes one endpoint
  # `ws://<hub-route>/<method>` (bare `ws://<hub-route>` when a hub has no
  # callable methods), method "SEND", protocol "ws" — so the existing
  # websocket tagger tags them. Method parameters (minus DI/service types)
  # become params (param_type "json").
  #
  # Hub classes
  # and their `MapHub<T>` mounts routinely live in different files
  # (`ChatHub.cs` vs `Program.cs`), so routes and hubs are collected across
  # every `.cs` file first, then joined.
  class SignalR < Analyzer
    analyzer_for "cs_signalr"

    include Common

    NON_EVENT_METHODS = Set{
      "OnConnectedAsync", "OnDisconnectedAsync", "OnConnected",
      "OnDisconnected", "OnReconnected", "Dispose", "DisposeAsync",
    }

    private record HubInfo,
      methods : Array(HubMethod),
      path : String,
      line : Int32

    private record HubMethod,
      name : String,
      params : Array(Param),
      line : Int32

    def analyze
      routes = {} of String => Set(String)
      hubs = {} of String => HubInfo

      files = get_files_by_extension(".cs").reject do |path|
        Common.csharp_test_path?(base_relative_path(path))
      end

      # Pass 1 — routes + mounted types across every file. A hub class and
      # its `MapHub<T>` mount routinely live in separate files, so the full
      # mounted-type set must be known before pass 2 decides whether a
      # custom-base class is a hub. `read_file_content` is cache-backed, so
      # the second read in pass 2 is cheap.
      files.each do |path|
        content = read_file_content(path)
        next unless content.includes?("MapHub")
        # Comments blanked: `MapHub<T>(/* x */ "/hub")` must still match.
        Noir::CSharpDeclParser.calls(content, ["MapHub"]).each do |call|
          hub_type = call.type_args.try { |type| Noir::CSharpDecl.simple_name(type).lchop('@') } || next
          route = call.argument("pattern").try(&.literal) || next
          (routes[hub_type] ||= Set(String).new) << route.strip('/')
        end
      rescue e
        logger.debug "Error scanning SignalR routes in #{path}: #{e}"
        next
      end

      # Pass 2 — hub classes and their callable methods.
      files.each do |path|
        content = read_file_content(path)
        next unless content.includes?("class")
        next unless content.includes?("Hub") || mounted_class?(content, routes)
        collect_hubs(content, path, hubs, routes)
      rescue e
        logger.debug "Error analyzing SignalR hub in #{path}: #{e}"
        next
      end

      emit(hubs, routes)
      @result
    end

    # Avoid compiling one regex per mounted type. A comment between the
    # keyword and name needs the full lexer to identify the class.
    private def mounted_class?(content : String, routes : Hash(String, Set(String))) : Bool
      return false if routes.empty?
      content.scan(/\bclass\b\s*(@?\w+|\/)/) do |m|
        return true if m[1] == "/" || routes.has_key?(m[1].lchop('@'))
      end
      false
    end

    private def collect_hubs(content : String, path : String,
                             hubs : Hash(String, HubInfo), routes : Hash(String, Set(String)))
      unit = Noir::CSharpDeclParser.parse(Noir::CSharpLexer.new(content))
      unit.types.each do |type|
        next if type.modifiers.includes?("abstract")
        next unless type.kind == "class"
        next unless type.base_name.in?("Hub", "DynamicHub") || routes.has_key?(type.name)
        seen = Set(String).new
        methods = type.methods.compact_map do |method|
          next unless method.public?
          next if method.static? || method.modifiers.includes?("override")
          next if NON_EVENT_METHODS.includes?(method.name)
          alias_attr = method.attributes.find { |attr| attr.name == "HubMethodName" }
          name = alias_attr.try(&.argument("name")).try(&.literal) || method.name
          next unless seen.add?(name)
          params = method.params.compact_map do |param|
            next if param.attributes.any? { |attr| attr.name.in?("FromServices", "FromKeyedServices") }
            next if Common.csharp_service_type?(param.type)
            Param.new(param.name, "", "json")
          end
          HubMethod.new(name, params, method.line + 1)
        end
        hubs[type.name] ||= HubInfo.new(methods, path, type.line + 1)
      end
    end

    private def emit(hubs : Hash(String, HubInfo), routes : Hash(String, Set(String)))
      hubs.each do |name, hub|
        (routes[name]? || [name]).each do |route|
          surface = route.empty? ? name : route
          if hub.methods.empty?
            @result << build_endpoint("ws://#{surface}", [] of Param, hub.path, hub.line)
          else
            hub.methods.each do |method|
              @result << build_endpoint("ws://#{surface}/#{method.name}", method.params.dup, hub.path, method.line)
            end
          end
        end
      end
    end

    private def build_endpoint(url : String, params : Array(Param), path : String, line : Int32) : Endpoint
      ep = Endpoint.new(url, "SEND", params, Details.new(PathInfo.new(path, line)))
      ep.protocol = "ws"
      ep
    end
  end
end
