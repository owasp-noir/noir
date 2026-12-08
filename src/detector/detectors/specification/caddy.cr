require "../../../models/detector"
require "../../../utils/json"
require "../../../models/code_locator"

module Detector::Specification
  class Caddy < Detector
    # Registers each Caddy config path in `CodeLocator`.
    detector_for "caddy", idempotent: false, extensions: %w[.json], basenames: %w[Caddyfile caddyfile]

    CADDYFILE_NAMES = {"Caddyfile", "caddyfile"}

    # Every `.json` in the tree reaches these guards. Both must match, so
    # they stay separate probes rather than a union.
    APPS_MARKER     = /"apps"/
    HTTP_APP_MARKER = /"http"/

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)

      base = File.basename(filename)
      if CADDYFILE_NAMES.includes?(base)
        CodeLocator.instance.push(Noir::LocatorKeys::CADDY_SPEC, filename)
        true
      elsif filename.ends_with?(".json")
        return false unless caddy_json?(file_contents)
        # The markers only say both words appear somewhere; an icon list
        # `[{"name":"apps","kind":"http"}]` or `{"apps":{"http":true}}` is not
        # a Caddy server config. Only the real `apps.http.servers` shape counts.
        http_app = parse_json_lenient(file_contents).as_h?.try(&.["apps"]?).try(&.as_h?).try(&.["http"]?).try(&.as_h?)
        return false unless http_app && http_app["servers"]?.try(&.as_h?)
        CodeLocator.instance.push(Noir::LocatorKeys::CADDY_SPEC, filename)
        true
      else
        false
      end
    rescue
      false
    end

    private def caddy_json?(content : String) : Bool
      # JSON-format Caddy configs always nest the HTTP app under
      # `apps.http`. Use that shape as the discriminator so we don't
      # claim every JSON file that happens to be in the tree.
      content_matches?(content, APPS_MARKER) && content_matches?(content, HTTP_APP_MARKER)
    end
  end
end
