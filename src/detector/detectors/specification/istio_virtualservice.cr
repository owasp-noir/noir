require "../../../models/detector"
require "../../../utils/yaml"
require "../../../models/code_locator"

module Detector::Specification
  class IstioVirtualservice < Detector
    # Registers each VirtualService manifest path in `CodeLocator`.
    detector_for "istio_virtualservice", extensions: %w[.yaml .yml], idempotent: false

    # Every `.yaml`/`.yml` in the tree reaches these guards. Both must
    # match, so they stay separate probes rather than a union.
    ISTIO_API_PREFIX_MARKER = /networking\.istio\.io\//
    # `kind: "VirtualService"` is as valid as the bare form and is what Helm
    # charts and generators emit; the marker has to allow the quotes or the
    # whole manifest is dropped before the parse ever runs.
    VIRTUAL_SERVICE_KIND_MARKER = /kind:[ \t]*["']?VirtualService\b/

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)
      # Substring guard first: the full `YAML.parse_all` below only runs on
      # the rare manifest that actually mentions Istio, instead of on every
      # YAML file of the scan (this detector is non-idempotent, so there is
      # no early-exit). Both checks must pass, so the order is free.
      return false unless virtual_service_present?(file_contents)
      return false unless valid_virtual_service_document?(filename, file_contents)

      CodeLocator.instance.push(Noir::LocatorKeys::ISTIO_VIRTUALSERVICE_SPEC, filename)
      true
    end

    # A Helm template is read through `parse_all_yaml_template`, as the
    # analyzer reads it. What still fails is recorded rather than dropped:
    # the markers above already say this is a route manifest.
    private def valid_virtual_service_document?(filename : String, content : String) : Bool
      parse_all_yaml_template(content).any? { |doc| virtual_service_doc?(doc) }
    rescue e
      record_unparsable_document(filename, e)
      false
    end

    private def virtual_service_doc?(doc : YAML::Any) : Bool
      return false unless root = doc.as_h?
      api_version = root[YAML::Any.new("apiVersion")]?.try(&.as_s?) || ""
      kind = root[YAML::Any.new("kind")]?.try(&.as_s?) || ""
      return true if api_version.includes?("networking.istio.io/") && kind == "VirtualService"

      if items = root[YAML::Any.new("items")]?.try(&.as_a?)
        return items.any? { |item| virtual_service_doc?(item) }
      end

      false
    end

    private def virtual_service_present?(content : String) : Bool
      content_matches?(content, ISTIO_API_PREFIX_MARKER) && content_matches?(content, VIRTUAL_SERVICE_KIND_MARKER)
    end
  end
end
