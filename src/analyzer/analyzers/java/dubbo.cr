require "../../../models/analyzer"
require "../../engines/java_engine"
require "../../../miniparsers/dubbo"
require "../../../utils/url_path"

module Analyzer::Java
  class Dubbo < Analyzer
    analyzer_for "java_dubbo"

    alias Service = Noir::Dubbo::Service

    def analyze
      files = get_files_by_extension(".java").reject { |path| JavaEngine.test_path?(base_relative_path(path)) }
      providers = [] of Tuple(String, Service)
      contracts = {} of String => Service
      parsed = Set(String).new
      files.each do |path|
        source = read_file_content(path)
        next unless source.includes?(Noir::Dubbo::SERVICE)
        parsed << path
        Noir::Dubbo.new(source).services.each do |service|
          if service.provider
            providers << {path, service}
          else
            contracts[service.name] = service
          end
        end
      end

      # Interfaces often live in a separate API module. Limit the second
      # parse to matching filenames, then join by qualified Java name.
      needed = providers.map { |_, service| "#{service.name.rpartition('.')[2]}.java" }.to_set
      files.each do |path|
        next if parsed.includes?(path) || !needed.includes?(File.basename(path))
        Noir::Dubbo.new(read_file_content(path)).services.each do |service|
          contracts[service.name] = service unless service.provider
        end
      end

      providers.each do |path, service|
        contract = contracts[service.name]?
        # Match by Java name and arity once per service. Ambiguous overloads
        # still export RPC methods, but cannot supply REST annotations.
        signatures = contract.try &.methods.group_by { |method| {method.name, method.inputs.size} }
        service.methods.each do |operation|
          declaration = if signatures
                          matches = signatures[{operation.name, operation.inputs.size}]? || next
                          matches.first if matches.size == 1
                        else
                          next unless operation.override || operation.mapping
                          nil
                        end
          details = Details.new(PathInfo.new(path, operation.line))
          inputs = operation.inputs.map { |arg| Param.new(arg.name, "", "json") }
          endpoint = Endpoint.new("dubbo://#{service.name}/#{operation.name}", "RPC", inputs, details)
          endpoint.protocol = "dubbo"
          @result << endpoint

          mapping = operation.mapping || declaration.try(&.mapping) || next
          prefix = service.mapping || contract.try(&.mapping)
          next unless mapping.enabled
          next if prefix && !prefix.enabled
          fields = operation.inputs.map_with_index do |field, i|
            field.kind ? field : (declaration.try(&.inputs[i]) || field)
          end
          add_rest(service.name, operation.name, prefix, mapping, fields, details)
        end
      end
      @result
    end

    # Native Triple REST @Mapping takes its base and method paths from
    # the interface and operation names when no path is specified.
    private def add_rest(service, operation, prefix, mapping, fields, details)
      bases = prefix.try(&.paths) || [] of String
      paths = mapping.paths
      verbs = mapping.verbs
      verbs = prefix.verbs if verbs.empty? && prefix
      bases = [service] if bases.empty?
      paths = [operation] if paths.empty?
      verbs = ["ANY"] if verbs.empty?
      bases.each do |base|
        paths.each do |suffix|
          url = Noir::URLPath.absolute_join(base, suffix)
          slots = Noir::URLPath.names(url, Noir::URLPath::BRACE_WORD, Noir::URLPath::BRACE_CONSTRAINT)
          params = slots.map { |name| Param.new(name, "", "path") }
          fields.each do |field|
            kind = field.kind || next
            next if kind == "path" && slots.includes?(field.wire_name)
            params << Param.new(field.wire_name, "", kind)
          end
          verbs.each { |verb| @result << Endpoint.new(url, verb, params, details) }
        end
      end
    end
  end
end
