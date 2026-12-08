require "../../../models/detector"

module Detector::Cfml
  class Coldbox < Detector
    detector_for "cfml_coldbox", extensions: %w[.cfc .cfm]

    # The router DSL and the ColdBox base classes. `coldbox.system` is the
    # framework namespace every ColdBox application references.
    ROUTER_DSL_RE = /(?<![\w.])(?:addRoute|resources)\s*\(|\.\s*to(?:Handler|View|Redirect|Response|ModuleRouting)\s*\(/i
    ROUTER_CFC_RE = /(?<![\w.])(?:route|addRoute|resources|setFullRewrites|get|post|put|patch|delete|group)\s*\(|\bfunction\s+configure\s*\(/i
    NAMESPACE_RE  = /coldbox\.system\b/i
    MODULE_RE     = /this\s*\.\s*(?:entryPoint|cfmapping)\s*=/i

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)

      base = File.basename(filename).downcase
      if base == "router.cfc"
        return content_matches?(file_contents, ROUTER_CFC_RE) || content_matches?(file_contents, NAMESPACE_RE)
      end

      return true if content_matches?(file_contents, NAMESPACE_RE)
      return true if base == "moduleconfig.cfc" && content_matches?(file_contents, MODULE_RE)
      return true if base == "routes.cfm" && content_matches?(file_contents, ROUTER_DSL_RE)

      false
    end
  end
end
