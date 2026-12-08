require "../../../models/detector"
require "../../../utils/yaml"
require "../../../models/code_locator"

module Detector::Specification
  class K8sGatewayApi < Detector
    # Registers each Gateway API manifest path in `CodeLocator`.
    detector_for "k8s_gateway_api", extensions: %w[.yaml .yml], idempotent: false

    # Every `.yaml`/`.yml` in the tree reaches these guards. Both must
    # match, so they stay separate probes rather than a union.
    GATEWAY_API_PREFIX_MARKER = /gateway\.networking\.k8s\.io\//
    # `kind: "HTTPRoute"` is as valid as the bare form and is what Helm charts
    # and generators emit; the marker has to allow the quotes or the whole
    # manifest is dropped before the parse ever runs.
    HTTP_ROUTE_KIND_MARKER = /kind:[ \t]*["']?HTTPRoute\b/

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)
      # Substring guard first: the full `YAML.parse_all` below only runs on
      # the rare manifest that actually mentions the Gateway API, instead of
      # on every YAML file of the scan (this detector is non-idempotent, so
      # there is no early-exit). Both checks must pass, so the order is free.
      return false unless route_present?(file_contents)
      return false unless valid_http_route_document?(filename, file_contents)

      CodeLocator.instance.push(Noir::LocatorKeys::K8S_GATEWAY_API_SPEC, filename)
      true
    end

    # A Helm template is read through `parse_all_yaml_template`, as the
    # analyzer reads it. What still fails is recorded rather than dropped:
    # the markers above already say this is a route manifest.
    private def valid_http_route_document?(filename : String, content : String) : Bool
      parse_all_yaml_template(content).any? { |doc| http_route_doc?(doc) }
    rescue e
      record_unparsable_document(filename, e)
      false
    end

    private def http_route_doc?(doc : YAML::Any) : Bool
      return false unless root = doc.as_h?
      api_version = root[YAML::Any.new("apiVersion")]?.try(&.as_s?) || ""
      kind = root[YAML::Any.new("kind")]?.try(&.as_s?) || ""
      return true if api_version.includes?("gateway.networking.k8s.io/") && kind == "HTTPRoute"

      if items = root[YAML::Any.new("items")]?.try(&.as_a?)
        return items.any? { |item| http_route_doc?(item) }
      end

      false
    end

    private def route_present?(content : String) : Bool
      content_matches?(content, GATEWAY_API_PREFIX_MARKER) && content_matches?(content, HTTP_ROUTE_KIND_MARKER)
    end
  end
end
