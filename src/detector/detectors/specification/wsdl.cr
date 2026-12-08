require "../../../models/detector"
require "../../../models/code_locator"

module Detector::Specification
  class WSDL < Detector
    # Registers WSDL paths in `CodeLocator` for the analyzer pass to
    # consume. Must keep running after the first match so every spec
    # in a multi-WSDL repo is captured.
    detector_for "wsdl", extensions: %w[.wsdl .xml], idempotent: false

    ROOT_ELEMENT_RE = /<(?:[\w.-]+:)?(?:definitions|description)\b/

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)
      return false unless content_matches?(file_contents, ROOT_ELEMENT_RE)
      return false unless file_contents.includes?("http://schemas.xmlsoap.org/wsdl/") ||
                          file_contents.includes?("http://www.w3.org/ns/wsdl")

      locator = CodeLocator.instance
      locator.push(Noir::LocatorKeys::WSDL_SPEC, filename)
      true
    end
  end
end
