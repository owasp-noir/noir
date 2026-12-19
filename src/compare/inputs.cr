require "../models/noir"
require "../config_initializer"

module Noir::Compare
  class InvalidInput < Exception
  end

  # Separate passes keep the chosen entry document out of the implementation
  # inventory, even when other specifications live alongside the source.
  module Inputs
    extend self

    def options(path : String)
      options = ConfigInitializer.default_options
      options["base"] = YAML::Any.new([YAML::Any.new(path)])
      options["nolog"] = YAML::Any.new(true)
      options
    end

    def implementation(options)
      app = NoirRunner.new(options)
      app.detect
      techs = app.techs.select { |tech| NoirTechs.view(tech) == "code" }
      failures = app.analyzer_failures
      routes = analysis_endpoints(options, techs, app.logger, failures)
      raise InvalidInput.new(failures.join("; ", &.message)) unless failures.empty?
      routes.select { |ep| ep.protocol == "http" && !ep.non_http? && !ep.internal && ep.details.technology }
    end

    def document(path : String) : Array(Endpoint)
      locator = CodeLocator.instance
      locator.reset_files
      SkippedFiles.clear
      info = File.info(path)
      raise InvalidInput.new("expected a regular file") unless info.file?
      if reason = MediaFilter.skip_check(path, info: info, sniff_binary: false)
        raise InvalidInput.new(reason)
      end
      content = locator.read_source(path) || raise InvalidInput.new("cannot read document as text")
      extension = File.extname(path).downcase
      root = if extension == ".json" || (!extension.in?(".yaml", ".yml") && content.lstrip.starts_with?('{'))
               JSON.parse(content)
             else
               Analyzer::Specification::SpecificationEngine.parse_spec_yaml(content)
             end
      settings = options(File.dirname(File.expand_path(path)))
      coverage = OpenAPICoverage.new
      routes = if root.as_h? && root["openapi"]?.try(&.to_s.matches?(/\A3\.\d+\.\d+\z/))
                 validate_paths(root, swagger: false)
                 oas3 = Analyzer::Specification::Oas3.new(settings)
                 oas3.openapi_coverage = coverage
                 oas3.analyze_contract(path, content, root)
               elsif root.as_h? && root["swagger"]?.try(&.to_s) == "2.0"
                 validate_paths(root, swagger: true)
                 oas2 = Analyzer::Specification::Oas2.new(settings)
                 oas2.openapi_coverage = coverage
                 oas2.analyze_contract(path, content, root)
               else
                 raise InvalidInput.new("expected OpenAPI 3.x or Swagger 2.0")
               end
      errors = SkippedFiles.failures
      raise InvalidInput.new(errors.join("; ", &.message)) unless errors.empty?
      if coverage.summary(errors)[:documents_read] != 1
        raise InvalidInput.new("could not read OpenAPI paths")
      end
      routes
    rescue ex
      raise InvalidInput.new("#{path}: #{ex.message || ex.class.name}")
    end

    # The scan analyzers deliberately tolerate malformed entries. An explicit
    # contract must not turn a skipped operation into a code-only route.
    private def validate_paths(root, *, swagger : Bool)
      methods = swagger ? Analyzer::Specification::Oas2::HTTP_METHODS : Analyzer::Specification::Oas3::HTTP_METHODS
      paths = root["paths"]?.try(&.as_h?) || raise InvalidInput.new("expected a paths mapping")
      paths.each do |key, item|
        path = key.to_s
        next if path.starts_with?("x-")
        unless path.starts_with?('/') && item.as_h?
          raise InvalidInput.new("invalid path item #{path.inspect}")
        end
        validate_parameters(item, path, swagger)
        item.as_h.each do |method, operation|
          name = method.to_s
          next if name.starts_with?("x-") || name.in?("$ref", "servers", "parameters", "summary", "description")
          if name == "additionalOperations" && !swagger
            operation.as_h.each { |verb, op| validate_parameters(op, "#{verb} #{path}", false) }
          elsif methods.includes?(name.downcase)
            validate_parameters(operation, "#{name} #{path}", swagger)
          else
            raise InvalidInput.new("unknown operation #{name} on #{path}")
          end
        end
      end
    end

    private def valid_parameter?(param, swagger)
      return false unless param.as_h?
      if ref = param["$ref"]?
        return !ref.as_s?.to_s.blank?
      end
      return false if param["name"]?.try(&.as_s?).to_s.blank?
      if required = param["required"]?
        return false if required.as_bool?.nil?
      end
      location = param["in"]?.try(&.as_s?)
      return param["required"]?.try(&.as_bool?) == true if location == "path"
      swagger ? location.in?("query", "header", "body", "formData") : location.in?("query", "header", "cookie")
    end

    private def validate_parameters(item, label, swagger)
      raise InvalidInput.new("expected a mapping for #{label}") unless item.as_h?
      if params = item["parameters"]?
        unless params.as_a?.try(&.all? { |p| valid_parameter?(p, swagger) })
          raise InvalidInput.new("invalid parameters for #{label}")
        end
      end
      if body = item["requestBody"]?
        unless body.as_h? && (body["$ref"]? || body["content"]?.try(&.as_h?))
          raise InvalidInput.new("invalid requestBody for #{label}")
        end
      end
    end
  end
end
