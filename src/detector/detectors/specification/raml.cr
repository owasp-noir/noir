require "../../../models/detector"
require "../../../utils/yaml"
require "../../../models/code_locator"

module Detector::Specification
  class RAML < Detector
    # Registers RAML spec paths in `CodeLocator`.
    detector_for "raml", extensions: %w[.raml .yaml .yml], idempotent: false

    # Every `.raml`/`.yaml`/`.yml` in the tree reaches this guard.
    # The RAML specification mandates `#%RAML` on the first line.
    RAML_MARKER = /\A\x{FEFF}?[ \t]*#%RAML\b/

    def detect(filename : String, file_contents : String) : Bool
      ext = File.extname(filename).downcase
      return false unless ext == ".raml" || ext == ".yaml" || ext == ".yml"
      return false unless content_matches?(file_contents, RAML_MARKER)

      begin
        YAML.parse(file_contents)
        CodeLocator.instance.push(Noir::LocatorKeys::RAML_SPEC, filename)
        true
      rescue e
        record_unparsable_document(filename, e)
        false
      end
    end
  end
end
