require "../../../models/detector"
require "../../../utils/yaml"
require "../../../utils/json"
require "../../../models/code_locator"

module Detector::Specification
  class ServerlessFramework < Detector
    # Registers each Serverless Framework config path in `CodeLocator`.
    detector_for "serverless_framework", idempotent: false,
      basenames: %w[serverless.yml serverless.yaml serverless.json]

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)

      base = File.basename(filename)
      begin
        if base.ends_with?(".json")
          return false unless serverless_doc?(parse_json_lenient(file_contents))
        else
          return false unless serverless_doc?(YAML.parse(file_contents))
        end
      rescue e
        record_unparsable_document(filename, e)
        return false
      end

      CodeLocator.instance.push(Noir::LocatorKeys::SERVERLESS_FRAMEWORK_SPEC, filename)
      true
    end

    private def serverless_doc?(data : JSON::Any) : Bool
      root = data.as_h?
      return false unless root
      has_service = root.has_key?("service")
      has_functions = root.has_key?("functions")
      has_provider = root.has_key?("provider")
      has_service && has_functions && has_provider
    rescue
      false
    end

    private def serverless_doc?(data : YAML::Any) : Bool
      root = data.as_h?
      return false unless root
      has_service = root.has_key?(YAML::Any.new("service"))
      has_functions = root.has_key?(YAML::Any.new("functions"))
      has_provider = root.has_key?(YAML::Any.new("provider"))
      has_service && has_functions && has_provider
    rescue
      false
    end
  end
end
