require "../../../models/detector"
require "../../../utils/yaml"
require "../../../models/code_locator"

module Detector::Specification
  class Kong < Detector
    detector_for "kong", extensions: %w[.yaml .yml], idempotent: false

    # Necessary-condition guard: both accepted shapes require one of these
    # literals somewhere in the document (`deck_shape?` needs a
    # `_format_version` key, `kic_shape?` an apiVersion containing
    # `configuration.konghq.com/`), so any YAML file without them can skip
    # the full parse. This detector is non-idempotent and previously parsed
    # every YAML file of the scan twice.
    KONG_MARKER = /_format_version|configuration\.konghq\.com\//

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)
      return false unless content_matches?(file_contents, KONG_MARKER)

      begin
        docs = parse_all_yaml_template(file_contents)
        if docs.any? { |data| kong_doc?(data) }
          CodeLocator.instance.push(Noir::LocatorKeys::KONG_SPEC, filename)
          return true
        end
      rescue e
        record_unparsable_document(filename, e)
      end

      false
    end

    private def kong_doc?(data : YAML::Any) : Bool
      if data_h = data.as_h?
        return true if deck_shape?(data_h)
        return true if kic_shape?(data_h)

        if items = data_h[YAML::Any.new("items")]?.try(&.as_a?)
          return items.any? { |item| kong_doc?(item) }
        end
      elsif data_a = data.as_a?
        return data_a.any? { |item| kong_doc?(item) }
      end

      false
    end

    private def deck_shape?(data_h : Hash(YAML::Any, YAML::Any)) : Bool
      has_format_version = data_h.has_key?(YAML::Any.new("_format_version"))
      has_services = !data_h[YAML::Any.new("services")]?.try(&.as_a?).nil?
      has_routes = !data_h[YAML::Any.new("routes")]?.try(&.as_a?).nil?
      has_format_version && (has_services || has_routes)
    end

    private def kic_shape?(data_h : Hash(YAML::Any, YAML::Any)) : Bool
      api_version = data_h[YAML::Any.new("apiVersion")]?.try(&.to_s) || ""
      kind = data_h[YAML::Any.new("kind")]?.try(&.to_s) || ""
      return false unless api_version.includes?("configuration.konghq.com/")
      {"KongIngress", "KongRoute"}.includes?(kind)
    end
  end
end
