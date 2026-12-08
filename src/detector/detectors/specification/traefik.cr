require "../../../models/detector"
require "../../../utils/yaml"
require "../../../models/code_locator"

module Detector::Specification
  class Traefik < Detector
    # Registers every Traefik config path in `CodeLocator`.
    detector_for "traefik", extensions: %w[.yaml .yml .toml], idempotent: false

    # Necessary-condition guard for the YAML branch: every accepted shape
    # requires one of these literals in the raw document — a `routers` key
    # (`traefik_dynamic_config?`, and the `traefik.http.routers.` label
    # fallback contains it too), a `kind: IngressRoute`, or a
    # `traefik.io/` apiVersion. Any YAML file without them skips the full
    # parse (this detector is non-idempotent and previously parsed every
    # YAML file of the scan twice).
    YAML_MARKER = /routers|IngressRoute/
    TOML_ROUTER = /^[ \t]*\[http\.routers\./m

    def detect(filename : String, file_contents : String) : Bool
      check = false
      ext = File.extname(filename).downcase

      if ext == ".toml"
        check = content_matches?(file_contents, TOML_ROUTER) && file_contents.includes?("rule")
      elsif (ext == ".yaml" || ext == ".yml") && content_matches?(file_contents, YAML_MARKER)
        begin
          docs = parse_all_yaml_template(file_contents)
          check = docs.any? do |data|
            traefik_dynamic_config?(data) ||
              ingress_route?(data) ||
              traefik_router_label?(data)
          end
        rescue e
          record_unparsable_document(filename, e)
        end
      end

      if check
        locator = CodeLocator.instance
        locator.push(Noir::LocatorKeys::TRAEFIK_SPEC, filename)
      end

      check
    end

    private def traefik_dynamic_config?(data : YAML::Any) : Bool
      return false unless root = data.as_h?
      http = root[YAML::Any.new("http")]?
      return false unless http_h = http.try(&.as_h?)
      routers = http_h[YAML::Any.new("routers")]?
      !routers.nil? && !!routers.try(&.as_h?)
    end

    private def ingress_route?(data : YAML::Any) : Bool
      return false unless root = data.as_h?
      kind = root[YAML::Any.new("kind")]?.try(&.as_s?) || ""
      if kind == "IngressRoute"
        api_version = root[YAML::Any.new("apiVersion")]?.try(&.as_s?) || ""
        return api_version.empty? || api_version.includes?("traefik.io/") || api_version.includes?("traefik.containo.us/")
      end

      if items = root[YAML::Any.new("items")]?.try(&.as_a?)
        return items.any? { |item| ingress_route?(item) }
      end

      false
    end

    private def traefik_router_label?(node : YAML::Any) : Bool
      if str = node.as_s?
        str.includes?("traefik.http.routers.")
      elsif arr = node.as_a?
        arr.any? { |item| traefik_router_label?(item) }
      elsif hash = node.as_h?
        hash.any? do |k, v|
          (k.as_s?.try(&.includes?("traefik.http.routers.")) || false) || traefik_router_label?(v)
        end
      else
        false
      end
    end
  end
end
