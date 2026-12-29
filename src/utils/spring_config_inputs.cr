require "yaml"

module Noir
  # A deployment supplied explicitly by the caller. Application sources
  # cannot ask us to read the host environment or contact a config server.
  class SpringConfigInputs
    alias Values = Hash(String, String)

    getter environment : Values
    getter overrides : Values
    @imports : Hash(YAML::Any, YAML::Any)?

    def initialize(options : YAML::Any? = nil)
      config = options.try(&.as_h?)
      @environment = scalar_map(config.try(&.["environment"]?))
      @imports = config.try(&.["imports"]?).try(&.as_h?)
      @overrides = Values.new
      # Bind the framework settings used before a mapping is resolved.
      @environment.each do |name, value|
        next unless name.starts_with?("SPRING_") || name.starts_with?("SERVER_") || name.starts_with?("MANAGEMENT_")
        @overrides[name.downcase.tr("_", ".")] = value
      end
      bind("server.servlet.context-path", "SERVER_SERVLET_CONTEXTPATH")
      bind("spring.webflux.base-path", "SPRING_WEBFLUX_BASEPATH")
      bind("management.endpoints.web.base-path", "MANAGEMENT_ENDPOINTS_WEB_BASEPATH")
    end

    def empty? : Bool
      @environment.empty? && !@imports
    end

    # A sanitized flat map, or a Config Server response whose first property
    # source has the highest priority. Only an exact import location matches.
    def snapshot(location : String) : Values?
      entry = @imports.try(&.[location]?) || return
      sources = entry.as_h?.try(&.["propertySources"]?).try(&.as_a?)
      return scalar_map(entry) unless sources

      result = Values.new
      sources.reverse_each do |source|
        result.merge!(scalar_map(source.as_h?.try(&.["source"]?)))
      end
      result
    end

    private def bind(key, name)
      if value = @environment[name]? || @environment[key.upcase.tr(".-", "__")]?
        @overrides[key] = value
      end
    end

    private def scalar_map(node : YAML::Any?) : Values
      result = Values.new
      node.try(&.as_h?).try &.each do |key, value|
        next unless name = key.as_s?
        case raw = value.raw
        when String, Bool, Int64, Float64
          result[name] = raw.to_s
        end
      end
      result
    end
  end
end
